// Descriptor-only plugin discovery for macOS (AU, VST3, CLAP), Linux (VST3, CLAP),
// and Windows (VST3, CLAP). Never loads binaries, spawns subprocesses, instantiates
// plugins, or reads user data.
package plugins

import "../config"
import pref "../preferences"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:unicode/utf8"

MAX_ROOTS :: 32
MAX_DEPTH :: 8
MAX_ENTRIES :: 8192
MAX_RESULTS :: 1024
MAX_DIAGNOSTICS :: 256

Format :: enum {
	AU,
	VST3,
	CLAP,
}

Format_Set :: bit_set[Format]

ALL_FORMATS :: Format_Set{.AU, .VST3, .CLAP}

Kind :: enum {
	Bundle,
	File,
}

OS_Layout :: enum {
	Darwin,
	Linux,
	Windows,
}

Root :: struct {
	path:     string,
	formats:  Format_Set, // empty defaults to ALL_FORMATS
	optional: bool, // true for standard OS roots where missing dir is normal
}

// Filesystem descriptor only: name is the filename stem, never a claimed plugin
// identity, vendor, or version.
Descriptor :: struct {
	format:    Format,
	kind:      Kind,
	name:      string,
	extension: string,
	basename:  string,
	path:      string,
	root:      string,
}

Diagnostic_Kind :: enum {
	Root_Invalid,
	Root_Missing,
	Root_Symlink,
	Root_Unreadable,
	Symlink_Skipped,
	Malformed_Bundle,
	Invalid_Name,
	Depth_Limit,
	Entry_Limit,
	Result_Limit,
}

Diagnostic :: struct {
	kind:    Diagnostic_Kind,
	path:    string,
	message: string,
}

Catalog :: struct {
	items:       []Descriptor,
	diagnostics: []Diagnostic,
	scanned:     int,
	truncated:   bool,
}

format_name :: proc(f: Format) -> string {
	switch f {
	case .AU:
		return "au"
	case .VST3:
		return "vst3"
	case .CLAP:
		return "clap"
	}
	return ""
}

// Standard discovery roots for the current host OS.
standard_roots :: proc(allocator := context.allocator) -> []Root {
	when ODIN_OS == .Windows {
		common, ok_common := os.lookup_env("COMMONPROGRAMFILES", allocator)
		defer if ok_common {delete(common, allocator)}
		local_app, ok_local := os.lookup_env("LOCALAPPDATA", allocator)
		defer if ok_local {delete(local_app, allocator)}
		return standard_roots_windows(common, local_app, allocator)
	} else {
		home, ok := os.lookup_env("HOME", allocator)
		defer if ok {delete(home, allocator)}
		when ODIN_OS == .Darwin {
			return standard_roots_for(.Darwin, home, allocator)
		} else {
			return standard_roots_for(.Linux, home, allocator)
		}
	}
}

// Explicit environment overrides isolate discovery. A saved folder adds
// to the system roots. As with standard_roots, release with destroy_roots.
user_roots :: proc(allocator := context.allocator) -> ([]Root, string) {
	if path, ok := os.lookup_env("SIG_PLUGIN_DIR", allocator); ok {
		if path != "" {
			if !os.is_absolute_path(path) || !utf8.valid_string(path) {
				delete(path, allocator)
				return nil, "SIG_PLUGIN_DIR must be an absolute path"
			}
			roots := make([]Root, 1, allocator)
			roots[0] = {
				path = path,
			}
			return roots, ""
		}
		delete(path, allocator)
	}
	settings, err := config.effective_settings()
	if err != "" {return nil, err}
	standard := standard_roots(allocator)
	custom := pref.get(&settings, "plugin_folder")
	if custom == "" {return standard, ""}
	for &r in standard {
		if r.path == custom {
			r.formats = ALL_FORMATS
			r.optional = false
			return standard, ""
		}
	}
	roots := make([]Root, len(standard) + 1, allocator)
	roots[0] = {
		path = strings.clone(custom, allocator),
	}
	copy(roots[1:], standard)
	delete(standard, allocator)
	return roots, ""
}

// Standard Windows VST3 and CLAP roots from CommonProgramFiles and LocalAppData.
standard_roots_windows :: proc(
	common_files: string = "",
	local_appdata: string = "",
	allocator := context.allocator,
) -> []Root {
	clean_common := trim_trailing_seps(common_files)
	if !valid_env_base(clean_common) {
		clean_common = `C:\Program Files\Common Files`
	}
	clean_local := trim_trailing_seps(local_appdata)
	has_local := valid_env_base(clean_local)

	roots := make([dynamic]Root, 0, 4, allocator)
	append(
		&roots,
		Root {
			path = fmt.aprintf(`%s\VST3`, clean_common, allocator = allocator),
			formats = {.VST3},
			optional = true,
		},
		Root {
			path = fmt.aprintf(`%s\CLAP`, clean_common, allocator = allocator),
			formats = {.CLAP},
			optional = true,
		},
	)
	if has_local {
		append(
			&roots,
			Root {
				path = fmt.aprintf(`%s\Programs\Common\VST3`, clean_local, allocator = allocator),
				formats = {.VST3},
				optional = true,
			},
			Root {
				path = fmt.aprintf(`%s\Programs\Common\CLAP`, clean_local, allocator = allocator),
				formats = {.CLAP},
				optional = true,
			},
		)
	}
	return roots[:]
}

// Standard discovery roots for an explicit OS layout and optional home directory.
standard_roots_for :: proc(
	layout: OS_Layout,
	home: string = "",
	allocator := context.allocator,
) -> []Root {
	clean_home := trim_trailing_seps(home)
	has_home := valid_env_base(clean_home)
	roots := make([dynamic]Root, 0, 8, allocator)
	switch layout {
	case .Darwin:
		append(
			&roots,
			Root {
				path = strings.clone("/Library/Audio/Plug-Ins/Components", allocator),
				formats = {.AU},
				optional = true,
			},
			Root {
				path = strings.clone("/Library/Audio/Plug-Ins/VST3", allocator),
				formats = {.VST3},
				optional = true,
			},
			Root {
				path = strings.clone("/Library/Audio/Plug-Ins/CLAP", allocator),
				formats = {.CLAP},
				optional = true,
			},
		)
		if has_home {
			append(
				&roots,
				Root {
					path = fmt.aprintf(
						"%s/Library/Audio/Plug-Ins/Components",
						clean_home,
						allocator = allocator,
					),
					formats = {.AU},
					optional = true,
				},
				Root {
					path = fmt.aprintf(
						"%s/Library/Audio/Plug-Ins/VST3",
						clean_home,
						allocator = allocator,
					),
					formats = {.VST3},
					optional = true,
				},
				Root {
					path = fmt.aprintf(
						"%s/Library/Audio/Plug-Ins/CLAP",
						clean_home,
						allocator = allocator,
					),
					formats = {.CLAP},
					optional = true,
				},
			)
		}
	case .Linux:
		append(
			&roots,
			Root {
				path = strings.clone("/usr/lib/vst3", allocator),
				formats = {.VST3},
				optional = true,
			},
			Root {
				path = strings.clone("/usr/local/lib/vst3", allocator),
				formats = {.VST3},
				optional = true,
			},
			Root {
				path = strings.clone("/usr/lib/clap", allocator),
				formats = {.CLAP},
				optional = true,
			},
			Root {
				path = strings.clone("/usr/local/lib/clap", allocator),
				formats = {.CLAP},
				optional = true,
			},
		)
		if has_home {
			append(
				&roots,
				Root {
					path = fmt.aprintf("%s/.vst3", clean_home, allocator = allocator),
					formats = {.VST3},
					optional = true,
				},
				Root {
					path = fmt.aprintf("%s/.clap", clean_home, allocator = allocator),
					formats = {.CLAP},
					optional = true,
				},
			)
		}
	case .Windows:
		delete(roots)
		local_app := ""
		if has_home {
			local_app = fmt.aprintf(`%s\AppData\Local`, clean_home, allocator = allocator)
		}
		defer if local_app != "" {delete(local_app, allocator)}
		return standard_roots_windows("", local_app, allocator)
	}
	return roots[:]
}

destroy_roots :: proc(roots: []Root, allocator := context.allocator) {
	for r in roots {
		delete(r.path, allocator)
	}
	delete(roots, allocator)
}

// Convenience scan for an explicit custom directory (e.g. CLI --directory).
scan_directory :: proc(
	dir: string,
	filter: Format_Set = ALL_FORMATS,
	allocator := context.allocator,
) -> Catalog {
	roots := [1]Root{{path = dir, formats = ALL_FORMATS, optional = false}}
	return scan(roots[:], filter, allocator)
}

// Bounded, deterministic, symlink-safe scan across caller-provided roots.
scan :: proc(
	roots: []Root,
	filter: Format_Set = ALL_FORMATS,
	allocator := context.allocator,
) -> Catalog {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	temp := vm.arena_allocator(&scratch)

	st := Scan_State {
		out_alloc = allocator,
		temp      = temp,
		items     = make([dynamic]Descriptor, 0, 16, allocator),
		diags     = make([dynamic]Diagnostic, 0, 8, allocator),
		visited   = make(map[Dir_Key]bool, 32, temp),
	}

	limit := min(len(roots), MAX_ROOTS)
	if len(roots) > MAX_ROOTS {
		st.truncated = true
		add_diag(&st, .Entry_Limit, "", "root count exceeds 32; extra roots skipped")
	}

	for root in roots[:limit] {
		effective := root.formats if root.formats != {} else ALL_FORMATS
		effective &= filter
		if effective == {} {continue}
		scan_root(&st, root.path, effective, root.optional)
	}

	slice.sort_by(st.items[:], compare_descriptor)
	slice.sort_by(st.diags[:], compare_diagnostic)

	return Catalog {
		items = st.items[:],
		diagnostics = st.diags[:],
		scanned = st.scanned,
		truncated = st.truncated,
	}
}

// Return a newly allocated filtered copy of descriptors matching formats.
filter_catalog :: proc(
	items: []Descriptor,
	formats: Format_Set,
	allocator := context.allocator,
) -> []Descriptor {
	out := make([dynamic]Descriptor, 0, len(items), allocator)
	for item in items {
		if item.format in formats {
			append(&out, item)
		}
	}
	return out[:]
}

destroy :: proc(cat: ^Catalog, allocator := context.allocator) {
	if cat == nil {return}
	for item in cat.items {
		delete(item.name, allocator)
		delete(item.basename, allocator)
		delete(item.path, allocator)
		delete(item.root, allocator)
	}
	delete(cat.items, allocator)
	for d in cat.diagnostics {
		delete(d.path, allocator)
		delete(d.message, allocator)
	}
	delete(cat.diagnostics, allocator)
	cat^ = {}
}

@(private)
Scan_State :: struct {
	out_alloc: mem.Allocator,
	temp:      mem.Allocator,
	items:     [dynamic]Descriptor,
	diags:     [dynamic]Diagnostic,
	visited:   map[Dir_Key]bool,
	scanned:   int,
	truncated: bool,
}

@(private)
add_diag :: proc(st: ^Scan_State, kind: Diagnostic_Kind, path, message: string) {
	if len(st.diags) >= MAX_DIAGNOSTICS {
		st.truncated = true
		return
	}
	append(
		&st.diags,
		Diagnostic {
			kind = kind,
			path = strings.clone(path, st.out_alloc),
			message = strings.clone(message, st.out_alloc),
		},
	)
}

@(private)
add_item :: proc(
	st: ^Scan_State,
	format: Format,
	kind: Kind,
	stem, ext, basename, full_path, root_path: string,
) -> bool {
	if len(st.items) >= MAX_RESULTS {
		st.truncated = true
		add_diag(st, .Result_Limit, full_path, "plugin result limit (1024) reached")
		return false
	}
	append(
		&st.items,
		Descriptor {
			format = format,
			kind = kind,
			name = strings.clone(stem, st.out_alloc),
			extension = ext,
			basename = strings.clone(basename, st.out_alloc),
			path = strings.clone(full_path, st.out_alloc),
			root = strings.clone(root_path, st.out_alloc),
		},
	)
	return true
}

@(private)
match_plugin_name :: proc(name: string) -> (format: Format, stem, ext: string, ok: bool) {
	if has_ascii_suffix_fold(name, ".component") {
		return .AU, name[:len(name) - len(".component")], ".component", true
	}
	if has_ascii_suffix_fold(name, ".vst3") {
		return .VST3, name[:len(name) - len(".vst3")], ".vst3", true
	}
	if has_ascii_suffix_fold(name, ".clap") {
		return .CLAP, name[:len(name) - len(".clap")], ".clap", true
	}
	return {}, "", "", false
}

@(private)
has_ascii_suffix_fold :: proc(s, suffix: string) -> bool {
	if len(s) < len(suffix) {return false}
	tail := s[len(s) - len(suffix):]
	for i in 0 ..< len(suffix) {
		a := tail[i]
		if a >= 'A' && a <= 'Z' {a += 'a' - 'A'}
		if a != suffix[i] {return false}
	}
	return true
}

@(private)
is_vst3_arch_dir :: proc(name: string) -> bool {
	if len(name) > len("-linux") && has_ascii_suffix_fold(name, "-linux") {return true}
	if len(name) > len("-win") && has_ascii_suffix_fold(name, "-win") {return true}
	return false
}

@(private)
trim_trailing_seps :: proc(path: string) -> string {
	s := path
	for len(s) > 1 {
		last := s[len(s) - 1]
		if last != '/' && last != '\\' {break}
		// Preserve Windows drive root such as "C:\".
		if len(s) == 3 && s[1] == ':' {break}
		s = s[:len(s) - 1]
	}
	return s
}

@(private)
valid_env_base :: proc(s: string) -> bool {
	return s != "" && !strings.contains(s, "\x00") && utf8.valid_string(s)
}

@(private = "file")
compare_descriptor :: proc(a, b: Descriptor) -> bool {
	if a.format != b.format {return a.format < b.format}
	if a.name != b.name {return a.name < b.name}
	return a.path < b.path
}

@(private = "file")
compare_diagnostic :: proc(a, b: Diagnostic) -> bool {
	if a.path != b.path {return a.path < b.path}
	if a.kind != b.kind {return a.kind < b.kind}
	return a.message < b.message
}
