package module
import "core:mem"
import "core:os"
import "core:strings"
import cf "core:sys/darwin/CoreFoundation"


@(private)
open_bundle :: proc(path: string, allocator: mem.Allocator) -> (Library, Error) {
	url := cf.URLCreateFromFileSystemRepresentation(
		nil,
		&raw_data(path)[0],
		cf.Index(len(path)),
		true,
	)
	if url == nil {return {}, .Not_Regular_File}
	defer cf.Release(url)
	bundle := cf.BundleCreate(nil, url)
	if bundle == nil {return {}, .Not_Regular_File}
	ok := false
	defer if !ok {cf.Release(bundle)}
	exe_url := cf.BundleCopyExecutableURL(bundle)
	if exe_url == nil {return {}, .Not_Regular_File}
	defer cf.Release(exe_url)
	buf: [4096]byte
	if !cf.URLGetFileSystemRepresentation(exe_url, true, &buf[0], len(buf)) {
		return {}, .Not_Regular_File
	}
	exe, stat_err := os.lstat(string(cstring(&buf[0])), allocator)
	if stat_err != nil {return {}, .Not_Regular_File}
	defer os.file_info_delete(exe, allocator)
	if exe.type != .Regular || exe.size <= 0 {return {}, .Not_Regular_File}
	if !cf.BundleLoadExecutable(bundle) {return {}, .Load_Failed}
	ok = true
	return {
			bundle = bundle,
			path = strings.clone_to_cstring(path, allocator),
			allocator = allocator,
		},
		.None
}

@(private)
bundle_symbol :: proc(lib: ^Library, name: cstring, data: bool) -> rawptr {
	key := cf.StringCreateWithCString(nil, name, cf.StringEncoding(cf.StringBuiltInEncodings.UTF8))
	if key == nil {return nil}
	defer cf.Release(key)
	if data {return cf.BundleGetDataPointerForName(cf.BundleRef(lib.bundle), key)}
	return cf.BundleGetFunctionPointerForName(cf.BundleRef(lib.bundle), key)
}
@(private)
close_bundle :: proc(lib: ^Library) {
	cf.BundleUnloadExecutable(cf.BundleRef(lib.bundle))
	cf.Release(lib.bundle)
}
