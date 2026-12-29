// Shared local WAV sample catalog.
//
// All callers supply the library root directory explicitly (production callers
// pass user_root(); tests pass temporary directories). Read-only operations never
// write to disk or create an absent root. Every nested path component and file
// operation runs descriptor-relative through src/files without following
// symlinks or reparse points or permitting path traversal.
//
// Allocation contract:
// - root(), scan(), and read() allocate their returned strings/slices on
//   context.allocator (typically the caller's request or frame arena).
// - Internal traversal, path parsing, and validation scratch use a local
//   virtual arena destroyed before return, so failed calls leave no scratch
//   allocations in the caller's arena and error strings are static literals.
// - matches() performs zero allocations.
package library

import "../audio"
import "../config"
import "../files"
import pref "../preferences"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

MAX_ENTRIES :: 8192
MAX_DEPTH :: 8
MAX_SCANNED :: 32768

Entry :: struct {
	path:  string,
	bytes: int,
}

Catalog :: struct {
	entries:   []Entry,
	truncated: bool,
	skipped:   int,
}

// Resolves the default shared sample library directory from
// $SIG_SAMPLE_LIBRARY, falling back to $HOME/Music/Sig/Samples on POSIX or
// $USERPROFILE\Music\Sig\Samples (then $HOME\Music\Sig\Samples) on Windows.
// Performs no filesystem operations. Allocates the returned string on
// context.allocator (typically the caller's arena); returns "" if no
// environment variable yields a valid non-empty path.
root :: proc() -> string {
	caller_alloc := context.allocator
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	temp := vm.arena_allocator(&scratch)

	if override, ok := os.lookup_env("SIG_SAMPLE_LIBRARY", temp); ok {
		clean := files.clean_dir(override)
		if valid_dir_arg(clean) {
			return strings.clone(clean, caller_alloc)
		}
	}

	return platform_default_root(caller_alloc, temp)
}

// Resolve local user preferences only on explicit library access. An
// unavailable removable drive must not silently redirect reads or writes.
user_root :: proc() -> (string, string) {
	alloc := context.allocator
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.allocator = vm.arena_allocator(&scratch)
	if env := os.get_env("SIG_SAMPLE_LIBRARY", context.allocator); env != "" {
		clean := files.clean_dir(env)
		if !valid_dir_arg(clean) {return "", "invalid SIG_SAMPLE_LIBRARY"}
		return strings.clone(clean, alloc), ""
	}
	s, why := config.effective_settings()
	if why != "" {return "", why}
	if path := pref.get(&s, "sample_library"); path != "" {
		fd, _, err := open_existing_dir(path)
		if err != "" {return "", err}
		files.close(fd)
		return strings.clone(path, alloc), ""
	}
	return platform_default_root(alloc, context.allocator), ""
}

// Scans dir for regular WAV files up to MAX_DEPTH subdirectories deep,
// returning at most MAX_ENTRIES deterministically sorted entries while bounding
// total examined directory entries at MAX_SCANNED.
//
// Read-only: an absent root directory returns an empty Catalog with no error
// and never creates dir. Ignores hidden entries, symlinks/reparse points,
// non-regular entries, non-WAV files, and files exceeding audio.MAX_FILE_BYTES
// (recording them in Catalog.skipped).
//
// Allocates Catalog.entries and each Entry.path on context.allocator (typically
// the caller's arena). Returns a static error string on failure.
scan :: proc(dir: string) -> (Catalog, string) {
	caller_alloc := context.allocator
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	temp := vm.arena_allocator(&scratch)
	context.allocator = temp

	clean_root := files.clean_dir(dir)
	if !valid_dir_arg(clean_root) {
		return {}, "invalid library directory"
	}

	root_fd, missing, open_err := open_existing_dir(clean_root)
	if missing {
		return {}, ""
	}
	if open_err != "" {
		return {}, open_err
	}

	root_key, id_ok := dir_identity(root_fd)
	if !id_ok {
		files.close(root_fd)
		return {}, "cannot inspect library directory"
	}

	st := Scan_State {
		temp    = temp,
		entries = make([dynamic]Entry, 0, 16, temp),
		visited = make(map[Dir_Key]bool, 32, temp),
	}
	st.visited[root_key] = true

	walk_dir(&st, root_fd, "", 0)

	if len(st.entries) == 0 {
		return Catalog{entries = nil, truncated = st.truncated, skipped = st.skipped}, ""
	}

	slice.sort_by(st.entries[:], compare_entry)
	out := make([]Entry, len(st.entries), caller_alloc)
	for e, i in st.entries {
		out[i] = Entry {
			path  = strings.clone(e.path, caller_alloc),
			bytes = e.bytes,
		}
	}
	return Catalog{entries = out, truncated = st.truncated, skipped = st.skipped}, ""
}

// Reads and validates a WAV file at slash-separated relative path under dir.
// Rejects path traversal, hidden components, non-WAV extensions,
// symlinks/reparse points on root or any nested component/file, non-regular
// files, files exceeding audio.MAX_FILE_BYTES, and invalid WAV payloads
// (checked via audio.validate).
//
// Allocates the returned byte slice on context.allocator (typically the
// caller's arena) only on success. Returns a static error string on failure.
read :: proc(dir, path: string) -> ([]byte, string) {
	caller_alloc := context.allocator
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	temp := vm.arena_allocator(&scratch)
	context.allocator = temp

	clean_root := files.clean_dir(dir)
	if !valid_dir_arg(clean_root) {
		return nil, "invalid library directory"
	}

	parents, leaf, path_err := split_rel_path(path, temp)
	if path_err != "" {
		return nil, path_err
	}

	root_fd, _, open_err := open_existing_dir(clean_root)
	if open_err != "" {
		return nil, open_err
	}

	target_fd, nest_err := open_nested_dir(root_fd, parents)
	if nest_err != "" {
		return nil, nest_err
	}
	defer files.close(target_fd)

	raw: []byte
	read_err: string
	when ODIN_OS == .Windows {
		raw, read_err = files.read_leaf(
			target_fd,
			leaf,
			audio.MAX_FILE_BYTES,
			temp,
			visible_only = true,
		)
	} else {
		raw, read_err = files.read_leaf(target_fd, leaf, audio.MAX_FILE_BYTES, temp)
	}
	if read_err != "" {
		return nil, diagnose_leaf_read_error(target_fd, leaf)
	}

	if wav_err := audio.validate(raw); wav_err != "" {
		return nil, wav_err
	}

	return slice.clone(raw, caller_alloc), ""
}

// Validates data with audio.validate (capped at audio.MAX_FILE_BYTES) and
// publishes it atomically to slash-separated relative path under dir without
// overwriting existing entries or following symlinks/reparse points.
//
// Nested saves require existing subdirectories under dir. Top-level saves
// automatically create dir (and missing ancestors below its deepest real
// parent) if absent, while rejecting symlinked targets or parents. Never writes
// to disk if path or WAV validation fails.
//
// Allocates only in an internal scratch arena; returns a static error string.
save :: proc(dir, path: string, data: []byte) -> string {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	temp := vm.arena_allocator(&scratch)
	context.allocator = temp

	if len(data) == 0 {
		return "empty WAV data"
	}
	if len(data) > audio.MAX_FILE_BYTES {
		return "WAV exceeds 16 MiB"
	}
	if wav_err := audio.validate(data); wav_err != "" {
		return wav_err
	}

	clean_root := files.clean_dir(dir)
	if !valid_dir_arg(clean_root) {
		return "invalid library directory"
	}

	parents, leaf, path_err := split_rel_path(path, temp)
	if path_err != "" {
		return path_err
	}

	target_fd: files.Directory = files.INVALID
	if len(parents) == 0 {
		err: string
		target_fd, err = ensure_root_dir(clean_root)
		if err != "" {
			return err
		}
	} else {
		root_fd, _, open_err := open_existing_dir(clean_root)
		if open_err != "" {
			return open_err
		}
		err: string
		target_fd, err = open_nested_dir(root_fd, parents)
		if err != "" {
			return err
		}
	}
	defer files.close(target_fd)

	if exist_err := check_leaf_absent(target_fd, leaf); exist_err != "" {
		return exist_err
	}

	if pub_err := files.publish_leaf(target_fd, leaf, data, false); pub_err != "" {
		if exist_err := check_leaf_absent(target_fd, leaf); exist_err != "" {
			return exist_err
		}
		return "cannot publish sample"
	}
	return ""
}

// Reports whether e.path matches every whitespace-separated token in search
// using Unicode-aware case-insensitive substring matching. Empty or
// whitespace-only search matches every entry. Performs zero allocations.
matches :: proc(e: Entry, search: string) -> bool {
	i := 0
	for i < len(search) {
		for i < len(search) {
			r, step := utf8.decode_rune_in_string(search[i:])
			if !unicode.is_space(r) {break}
			i += step
		}
		if i >= len(search) {break}
		start := i
		for i < len(search) {
			r, step := utf8.decode_rune_in_string(search[i:])
			if unicode.is_space(r) {break}
			i += step
		}
		if !contains_fold(e.path, search[start:i]) {
			return false
		}
	}
	return true
}

@(private)
Scan_State :: struct {
	temp:            mem.Allocator,
	entries:         [dynamic]Entry,
	visited:         map[Dir_Key]bool,
	scanned:         int,
	skipped:         int,
	truncated:       bool,
	hit_entry_limit: bool,
}

@(private)
valid_dir_arg :: proc(clean: string) -> bool {
	return clean != "" && !strings.contains(clean, "\x00") && utf8.valid_string(clean)
}

@(private)
is_wav_name :: proc(name: string) -> bool {
	if len(name) <= 4 {return false}
	tail := name[len(name) - 4:]
	return(
		tail[0] == '.' &&
		(tail[1] == 'w' || tail[1] == 'W') &&
		(tail[2] == 'a' || tail[2] == 'A') &&
		(tail[3] == 'v' || tail[3] == 'V') \
	)
}

@(private = "file")
split_rel_path :: proc(
	path: string,
	allocator: mem.Allocator,
) -> (
	parents: []string,
	leaf: string,
	err: string,
) {
	if path == "" || !utf8.valid_string(path) || strings.contains_any(path, "\\\x00") {
		return nil, "", "invalid sample path"
	}
	when ODIN_OS == .Windows {
		if strings.index_byte(path, ':') >= 0 {
			return nil, "", "invalid sample path"
		}
	}
	if path[0] == '/' || path[len(path) - 1] == '/' {
		return nil, "", "sample path must be relative to library"
	}

	parts := make([dynamic]string, 0, MAX_DEPTH + 1, allocator)
	rest := path
	for {
		sep := strings.index_byte(rest, '/')
		comp := rest if sep < 0 else rest[:sep]
		if comp == "" || comp == "." || comp == ".." || len(comp) > 255 {
			return nil, "", "invalid sample path component"
		}
		if comp[0] == '.' {
			return nil, "", "hidden sample path is not allowed"
		}
		when ODIN_OS == .Windows {
			if !files.plain_leaf(comp) {return nil, "", "invalid sample path component"}
		}
		append(&parts, comp)
		if sep < 0 {break}
		if len(parts) > MAX_DEPTH {
			return nil, "", "sample path exceeds maximum depth"
		}
		rest = rest[sep + 1:]
	}

	leaf = parts[len(parts) - 1]
	if !is_wav_name(leaf) {
		return nil, "", "sample path must end with .wav"
	}
	return parts[:len(parts) - 1], leaf, ""
}

// Opens clean_root if it exists, or creates missing directories below its
// deepest existing real directory using descriptor-relative files.create_child
// and files.directory_child. Never follows a symlink/reparse point at
// clean_root or at any existing ancestor below it.
@(private = "file")
ensure_root_dir :: proc(clean_root: string) -> (files.Directory, string) {
	missing_comps := make([dynamic]string, 0, 8)
	cur := clean_root
	dir_fd: files.Directory = files.INVALID

	for {
		opened, missing, open_err := open_existing_dir(cur)
		if open_err == "" {
			dir_fd = opened
			break
		}
		if !missing {
			return files.INVALID, open_err
		}
		if len(missing_comps) >= 64 {
			return files.INVALID, "cannot create library directory"
		}
		parent, comp, ok := split_parent_dir(cur)
		if !ok || !valid_root_component(comp) {
			return files.INVALID, "invalid library directory"
		}
		append(&missing_comps, comp)
		cur = parent
	}

	for i := len(missing_comps) - 1; i >= 0; i -= 1 {
		comp := missing_comps[i]
		if create_err := files.create_child(dir_fd, comp);
		   create_err != "" && create_err != "output directory already exists" {
			files.close(dir_fd)
			return files.INVALID, "cannot create library directory"
		}
		next := files.directory_child(dir_fd, comp)
		if next == files.INVALID {
			err := diagnose_child_dir_error(dir_fd, comp)
			files.close(dir_fd)
			return files.INVALID, err
		}
		files.close(dir_fd)
		dir_fd = next
	}
	return dir_fd, ""
}

// Takes ownership of root_fd; closes it on error or as traversal advances.
@(private = "file")
open_nested_dir :: proc(root_fd: files.Directory, parents: []string) -> (files.Directory, string) {
	cur := root_fd
	for comp in parents {
		next: files.Directory
		when ODIN_OS == .Windows {
			next = files.directory_child(cur, comp, visible_only = true)
		} else {
			next = files.directory_child(cur, comp)
		}
		if next == files.INVALID {
			err := diagnose_child_dir_error(cur, comp)
			files.close(cur)
			return files.INVALID, err
		}
		files.close(cur)
		cur = next
	}
	return cur, ""
}

@(private = "file")
compare_entry :: proc(a, b: Entry) -> bool {
	return a.path < b.path
}

@(private = "file")
contains_fold :: proc(haystack, needle: string) -> bool {
	if len(needle) == 0 {return true}
	first_needle, needle_step := utf8.decode_rune_in_string(needle)
	first_needle = unicode.to_lower(first_needle)
	rest_needle := needle[needle_step:]

	for i := 0; i < len(haystack); {
		hr, hstep := utf8.decode_rune_in_string(haystack[i:])
		if unicode.to_lower(hr) == first_needle {
			if has_prefix_fold(haystack[i + hstep:], rest_needle) {
				return true
			}
		}
		i += hstep
	}
	return false
}

@(private = "file")
has_prefix_fold :: proc(s, prefix: string) -> bool {
	si, pi := 0, 0
	for pi < len(prefix) {
		if si >= len(s) {return false}
		sr, sstep := utf8.decode_rune_in_string(s[si:])
		pr, pstep := utf8.decode_rune_in_string(prefix[pi:])
		if unicode.to_lower(sr) != unicode.to_lower(pr) {return false}
		si += sstep
		pi += pstep
	}
	return true
}
