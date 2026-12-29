// Shared loader for a single explicitly trusted module. Never used in discovery.
package module

import "core:dynlib"
import "core:mem"
import "core:os"
import "core:strings"
import "core:unicode/utf8"


Library :: struct {
	handle:    dynlib.Library,
	bundle:    rawptr,
	path:      cstring,
	allocator: mem.Allocator,
}

Error :: enum {
	None,
	Invalid_Path,
	Not_Regular_File,
	Load_Failed,
}

open :: proc(
	path: string,
	ext: string,
	allocator := context.allocator,
) -> (
	lib: Library,
	err: Error,
) {
	if len(path) == 0 ||
	   len(path) > 4096 ||
	   !utf8.valid_string(path) ||
	   strings.contains(path, "\x00") {
		return {}, .Invalid_Path
	}
	info, why := os.lstat(path, allocator)
	if why != nil {return {}, .Not_Regular_File}
	defer os.file_info_delete(info, allocator)
	// Always pass an absolute filename to the loader. A bare filename could
	// otherwise load a different module via the dynamic library search path.
	binary := info.fullpath
	if info.type == .Directory && strings.has_suffix(info.name, ext) {
		when ODIN_OS == .Darwin {
			return open_bundle(info.fullpath, allocator)
		} else {
			if ext != ".vst3" {return {}, .Not_Regular_File}
			arch := "arm64" if ODIN_ARCH == .arm64 else "x86_64"
			when ODIN_OS == .Windows {
				binary = strings.concatenate(
					{info.fullpath, "/Contents/", arch, "-win/", info.name},
					allocator,
				)
			} else {
				if ODIN_ARCH == .arm64 {arch = "aarch64"}
				binary = strings.concatenate(
					{
						info.fullpath,
						"/Contents/",
						arch,
						"-linux/",
						strings.trim_suffix(info.name, ext),
						".so",
					},
					allocator,
				)
			}
			defer delete(binary, allocator)
			exe, stat_err := os.lstat(binary, allocator)
			if stat_err != nil {return {}, .Not_Regular_File}
			defer os.file_info_delete(exe, allocator)
			if exe.type != .Regular || exe.size <= 0 {return {}, .Not_Regular_File}
			return load_file(exe.fullpath, allocator)
		}
	}
	if info.type != .Regular || info.size <= 0 {return {}, .Not_Regular_File}
	when ODIN_OS == .Darwin {
		if ext == ".vst3" {return {}, .Not_Regular_File}
	}
	return load_file(binary, allocator)
}

@(private)
load_file :: proc(binary: string, allocator: mem.Allocator) -> (Library, Error) {
	cpath := strings.clone_to_cstring(binary, allocator)
	handle, loaded := dynlib.load_library(binary, false, allocator)
	if !loaded || handle == nil {
		delete(cpath, allocator)
		return {}, .Load_Failed
	}
	return {handle = handle, path = cpath, allocator = allocator}, .None
}

symbol :: proc(lib: ^Library, name: cstring, data := false) -> rawptr {
	when ODIN_OS == .Darwin {
		if lib.bundle != nil {
			return bundle_symbol(lib, name, data)
		}
	}
	ptr, _ := dynlib.symbol_address(lib.handle, string(name), lib.allocator)
	return ptr
}

close :: proc(lib: ^Library) -> bool {
	unloaded := true
	when ODIN_OS == .Darwin {
		if lib.bundle != nil {
			close_bundle(lib)
		}
	}
	if lib.handle != nil {unloaded = dynlib.unload_library(lib.handle)}
	delete(lib.path, lib.allocator)
	lib^ = {}
	return unloaded
}
