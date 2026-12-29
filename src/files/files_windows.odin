#+build windows

// Descriptor-relative Windows NT file and directory primitives. Writers hold
// one stable directory handle across reads, streaming temp writes and atomic
// publication without re-resolving paths or trusting symlink/reparse leaves.
package files

import "base:intrinsics"
import "core:crypto"
import "core:fmt"
import "core:strings"
import win32 "core:sys/windows"

Directory :: distinct int
INVALID :: Directory(-1)

Writer :: struct {
	dir:      Directory,
	owns_dir: bool,
	fd:       win32.HANDLE,
	has_fd:   bool,
	tmp:      [28]byte,
	has_tmp:  bool,
	leaf:     []u16,
}

@(private = "file")
OBJ_CASE_INSENSITIVE :: win32.ULONG(0x00000040)

@(private = "file")
FILE_DIRECTORY_FILE :: win32.ULONG(0x00000001)
@(private = "file")
FILE_SYNCHRONOUS_IO_NONALERT :: win32.ULONG(0x00000020)
@(private = "file")
FILE_OPEN_REPARSE_POINT :: win32.ULONG(0x00200000)

@(private = "file")
FILE_RENAME_REPLACE_IF_EXISTS :: win32.ULONG(0x00000001)
@(private = "file")
FILE_RENAME_POSIX_SEMANTICS :: win32.ULONG(0x00000002)

@(private = "file")
FILE_DISPOSITION_DELETE :: win32.ULONG(0x00000001)
@(private = "file")
FILE_DISPOSITION_POSIX_SEMANTICS :: win32.ULONG(0x00000002)

@(private = "file")
STATUS_INVALID_INFO_CLASS :: u32(0xC0000003)
@(private = "file")
STATUS_INVALID_PARAMETER :: u32(0xC000000D)
@(private = "file")
STATUS_NO_SUCH_FILE :: u32(0xC000000F)
@(private = "file")
STATUS_ACCESS_DENIED :: u32(0xC0000022)
@(private = "file")
STATUS_OBJECT_NAME_INVALID :: u32(0xC0000033)
@(private = "file")
STATUS_OBJECT_NAME_NOT_FOUND :: u32(0xC0000034)
@(private = "file")
STATUS_OBJECT_NAME_COLLISION :: u32(0xC0000035)
@(private = "file")
STATUS_OBJECT_PATH_INVALID :: u32(0xC0000039)
@(private = "file")
STATUS_OBJECT_PATH_NOT_FOUND :: u32(0xC000003A)
@(private = "file")
STATUS_OBJECT_PATH_SYNTAX_BAD :: u32(0xC000003B)
@(private = "file")
STATUS_SHARING_VIOLATION :: u32(0xC0000043)
@(private = "file")
STATUS_DELETE_PENDING :: u32(0xC0000056)
@(private = "file")
STATUS_PRIVILEGE_NOT_HELD :: u32(0xC0000061)
@(private = "file")
STATUS_MEDIA_WRITE_PROTECTED :: u32(0xC00000A2)
@(private = "file")
STATUS_NOT_SUPPORTED :: u32(0xC00000BB)
@(private = "file")
STATUS_NOT_A_DIRECTORY :: u32(0xC0000103)
@(private = "file")
STATUS_REPARSE_POINT_ENCOUNTERED :: u32(0xC000050B)
@(private = "file")
STATUS_STOPPED_ON_SYMLINK :: u32(0x8000002D)

@(private = "file")
MAX_IO_CHUNK :: 1 << 30

@(private = "file")
FILE_RENAME_INFORMATION :: struct {
	flags:            win32.ULONG,
	root_directory:   win32.HANDLE,
	file_name_length: win32.ULONG,
	file_name:        [1]win32.WCHAR,
}
#assert(offset_of(FILE_RENAME_INFORMATION, flags) == 0)
#assert(offset_of(FILE_RENAME_INFORMATION, root_directory) == 8)
#assert(offset_of(FILE_RENAME_INFORMATION, file_name_length) == 16)
#assert(offset_of(FILE_RENAME_INFORMATION, file_name) == 20)

@(private = "file")
FILE_DISPOSITION_INFORMATION :: struct {
	delete_file: win32.BOOLEAN,
}
#assert(size_of(FILE_DISPOSITION_INFORMATION) == 1)

@(private = "file")
FILE_DISPOSITION_INFORMATION_EX :: struct {
	flags: win32.ULONG,
}
#assert(size_of(FILE_DISPOSITION_INFORMATION_EX) == 4)

@(private = "file")
Nt_Set_Information_File_Proc :: #type proc "system" (
	FileHandle: win32.HANDLE,
	IoStatusBlock: win32.PIO_STATUS_BLOCK,
	FileInformation: win32.PVOID,
	Length: win32.ULONG,
	FileInformationClass: win32.FILE_INFORMATION_CLASS,
) -> win32.NTSTATUS

@(private = "file")
Rtl_Dos_Path_To_Nt_Path_Proc :: #type proc "system" (
	DosFileName: win32.LPCWSTR,
	NtFileName: win32.PUNICODE_STRING,
	FilePart: ^win32.LPWSTR,
	RelativeName: win32.PVOID,
) -> win32.NTSTATUS

@(private = "file")
Rtl_Free_Unicode_String_Proc :: #type proc "system" (UnicodeString: win32.PUNICODE_STRING)

@(private = "file")
g_nt_set_info: rawptr
@(private = "file")
g_rtl_dos_to_nt: rawptr
@(private = "file")
g_rtl_free_us: rawptr

close :: proc(fd: Directory) {
	if valid_dir(fd) {
		win32.CloseHandle(dir_handle(fd))
	}
}

clean_dir :: proc(path: string) -> string {
	s := path
	min_len := root_prefix_len(s)
	for {
		for len(s) > min_len && is_sep(s[len(s) - 1]) {
			s = s[:len(s) - 1]
		}
		if len(s) >= 2 && is_sep(s[len(s) - 2]) && s[len(s) - 1] == '.' {
			cut := len(s) - 2
			if cut < min_len {
				return s[:min_len]
			}
			s = s[:cut]
			continue
		}
		return s
	}
}

real_dir :: proc(path: string) -> bool {
	clean := clean_dir(path)
	if clean == "" || strings.contains(clean, "\x00") {
		return false
	}
	h, status := nt_open_path(
		clean,
		win32.FILE_READ_ATTRIBUTES | win32.SYNCHRONIZE,
		win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
		win32.FILE_OPEN,
		FILE_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT | FILE_SYNCHRONOUS_IO_NONALERT,
	)
	if !nt_success(status) {
		return false
	}
	defer win32.CloseHandle(h)
	basic: win32.FILE_BASIC_INFO
	if !win32.GetFileInformationByHandleEx(h, .FileBasicInfo, &basic, size_of(basic)) {
		return false
	}
	return(
		(basic.FileAttributes & win32.FILE_ATTRIBUTE_DIRECTORY) != 0 &&
		(basic.FileAttributes & win32.FILE_ATTRIBUTE_REPARSE_POINT) == 0 \
	)
}

open_dir :: proc(path: string) -> (Directory, string) {
	return open_dir_mode(path, false)
}

acquire :: proc(root: string) -> (Directory, string) {
	return open_dir_mode(root, true)
}

directory_child :: proc(parent: Directory, leaf: string, visible_only := false) -> Directory {
	if !valid_dir(parent) || !plain_leaf(leaf) {
		return INVALID
	}
	h, status := nt_open_relative(
		parent,
		leaf,
		win32.FILE_LIST_DIRECTORY |
		win32.FILE_READ_ATTRIBUTES |
		win32.FILE_TRAVERSE |
		win32.SYNCHRONIZE,
		win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
		win32.FILE_OPEN,
		FILE_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT | FILE_SYNCHRONOUS_IO_NONALERT,
	)
	if !nt_success(status) {
		return INVALID
	}
	basic: win32.FILE_BASIC_INFO
	if !win32.GetFileInformationByHandleEx(h, .FileBasicInfo, &basic, size_of(basic)) ||
	   (basic.FileAttributes & win32.FILE_ATTRIBUTE_DIRECTORY) == 0 ||
	   (visible_only && (basic.FileAttributes & win32.FILE_ATTRIBUTE_HIDDEN) != 0) ||
	   (basic.FileAttributes & win32.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		win32.CloseHandle(h)
		return INVALID
	}
	d := handle_to_dir(h)
	if d == INVALID {
		win32.CloseHandle(h)
	}
	return d
}

subdir :: proc(root, child: string) -> Directory {
	parent, err := open_dir(root)
	if err != "" {
		return INVALID
	}
	defer close(parent)
	return directory_child(parent, child)
}

create_child :: proc(dir: Directory, leaf: string) -> string {
	if !valid_dir(dir) {
		return "invalid directory descriptor"
	}
	if !plain_leaf(leaf) {
		return "invalid directory name"
	}
	h, status := nt_open_relative(
		dir,
		leaf,
		win32.FILE_LIST_DIRECTORY | win32.FILE_READ_ATTRIBUTES | win32.SYNCHRONIZE,
		win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
		win32.FILE_CREATE,
		FILE_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT | FILE_SYNCHRONOUS_IO_NONALERT,
	)
	if nt_success(status) {
		win32.CloseHandle(h)
		return ""
	}
	switch u32(status) {
	case STATUS_OBJECT_NAME_COLLISION:
		return "output directory already exists"
	case STATUS_OBJECT_NAME_NOT_FOUND,
	     STATUS_OBJECT_PATH_NOT_FOUND,
	     STATUS_NO_SUCH_FILE,
	     STATUS_DELETE_PENDING:
		return "parent directory missing"
	case STATUS_NOT_A_DIRECTORY:
		return "parent path is not a directory"
	case STATUS_OBJECT_NAME_INVALID:
		return "invalid directory name"
	case STATUS_ACCESS_DENIED, STATUS_PRIVILEGE_NOT_HELD, STATUS_MEDIA_WRITE_PROTECTED:
		return "cannot create output directory"
	case:
		return "cannot create output directory"
	}
}

remove_empty_child :: proc(dir: Directory, leaf: string) {
	if !valid_dir(dir) || !plain_leaf(leaf) {
		return
	}
	h, status := nt_open_relative(
		dir,
		leaf,
		win32.DELETE | win32.FILE_READ_ATTRIBUTES | win32.SYNCHRONIZE,
		win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
		win32.FILE_OPEN,
		FILE_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT | FILE_SYNCHRONOUS_IO_NONALERT,
	)
	if !nt_success(status) {
		return
	}
	defer win32.CloseHandle(h)
	basic: win32.FILE_BASIC_INFO
	if !win32.GetFileInformationByHandleEx(h, .FileBasicInfo, &basic, size_of(basic)) ||
	   (basic.FileAttributes & win32.FILE_ATTRIBUTE_DIRECTORY) == 0 ||
	   (basic.FileAttributes & win32.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		return
	}
	mark_handle_for_delete(h)
}

sync_dir :: proc(dir: Directory) {
	if !valid_dir(dir) {
		return
	}
	// Best effort: directory handles without write data access (e.g. open_dir)
	// or volumes without directory flush privileges return ERROR_ACCESS_DENIED.
	win32.FlushFileBuffers(dir_handle(dir))
}

matches :: proc(fd: Directory, path: string) -> bool {
	if !valid_dir(fd) {
		return false
	}
	clean := clean_dir(path)
	if clean == "" || strings.contains(clean, "\x00") {
		return false
	}
	a_handle := dir_handle(fd)
	a_basic: win32.FILE_BASIC_INFO
	if !win32.GetFileInformationByHandleEx(a_handle, .FileBasicInfo, &a_basic, size_of(a_basic)) ||
	   (a_basic.FileAttributes & win32.FILE_ATTRIBUTE_DIRECTORY) == 0 ||
	   (a_basic.FileAttributes & win32.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		return false
	}

	b_handle, status := nt_open_path(
		clean,
		win32.FILE_READ_ATTRIBUTES | win32.SYNCHRONIZE,
		win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
		win32.FILE_OPEN,
		FILE_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT | FILE_SYNCHRONOUS_IO_NONALERT,
	)
	if !nt_success(status) {
		return false
	}
	defer win32.CloseHandle(b_handle)

	b_basic: win32.FILE_BASIC_INFO
	if !win32.GetFileInformationByHandleEx(b_handle, .FileBasicInfo, &b_basic, size_of(b_basic)) ||
	   (b_basic.FileAttributes & win32.FILE_ATTRIBUTE_DIRECTORY) == 0 ||
	   (b_basic.FileAttributes & win32.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		return false
	}

	a_id, b_id: win32.FILE_ID_INFO
	if win32.GetFileInformationByHandleEx(a_handle, .FileIdInfo, &a_id, size_of(a_id)) &&
	   win32.GetFileInformationByHandleEx(b_handle, .FileIdInfo, &b_id, size_of(b_id)) {
		return(
			a_id.VolumeSerialNumber == b_id.VolumeSerialNumber &&
			a_id.FileId.Identifier == b_id.FileId.Identifier \
		)
	}

	a_info, b_info: win32.BY_HANDLE_FILE_INFORMATION
	if !win32.GetFileInformationByHandle(a_handle, &a_info) ||
	   !win32.GetFileInformationByHandle(b_handle, &b_info) {
		return false
	}
	return(
		a_info.dwVolumeSerialNumber == b_info.dwVolumeSerialNumber &&
		a_info.nFileIndexHigh == b_info.nFileIndexHigh &&
		a_info.nFileIndexLow == b_info.nFileIndexLow \
	)
}

// A bounded regular file, pinned across format checks and incremental reads.
// Close once, and do not share a reader between concurrent callers.
Reader :: struct {
	fd:   win32.HANDLE,
	size: int,
}

open_reader :: proc(path: string, limit: int) -> (Reader, string) {
	if path == "" || strings.contains(path, "\x00") || limit < 1 {
		return {}, "invalid path"
	}
	h, status := nt_open_path(
		path,
		win32.FILE_READ_DATA | win32.FILE_READ_ATTRIBUTES | win32.SYNCHRONIZE,
		win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
		win32.FILE_OPEN,
		win32.FILE_NON_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT | FILE_SYNCHRONOUS_IO_NONALERT,
	)
	if !nt_success(status) {
		return {}, fmt.aprintf("cannot open %s", path)
	}
	return checked_reader(h, path, limit)
}

read :: proc(path: string, limit: int) -> ([]byte, string) {
	r, err := open_reader(path, limit)
	if err != "" {return nil, err}
	return read_all(&r)
}

read_child :: proc(dir, name: string, limit: int) -> ([]byte, string) {
	if !plain_leaf(name) {
		return nil, "invalid asset name"
	}
	fd, err := open_dir(dir)
	if err != "" {
		return nil, err
	}
	defer close(fd)
	return read_leaf(fd, name, limit)
}

read_leaf :: proc(
	dir: Directory,
	leaf: string,
	limit: int,
	allocator := context.allocator,
	visible_only := false,
) -> (
	[]byte,
	string,
) {
	r, err := open_leaf_reader(dir, leaf, limit, visible_only)
	if err != "" {return nil, err}
	return read_all(&r, allocator)
}

begin :: proc(path: string, dir: Directory = INVALID, readable := false) -> (Writer, string) {
	w := Writer {
		dir = INVALID,
		fd  = win32.INVALID_HANDLE_VALUE,
	}
	leaf := path
	if dir == INVALID {
		if path == "" || strings.contains(path, "\x00") {
			return w, "invalid path"
		}
		parent: string
		parent, leaf = split_parent_leaf(path)
		if !plain_leaf(leaf) {
			return w, "invalid file name"
		}
		opened, err := open_dir(parent)
		if err != "" {
			return w, err
		}
		w.dir = opened
		w.owns_dir = true
	} else {
		if !valid_dir(dir) {
			return w, "invalid directory descriptor"
		}
		if !plain_leaf(leaf) {
			return w, "invalid file name"
		}
		w.dir = dir
	}

	leaf_utf16 := win32.utf8_to_utf16_alloc(leaf, context.allocator)
	if len(leaf_utf16) == 0 || len(leaf_utf16) * size_of(u16) > int(max(u16)) - 2 {
		delete(leaf_utf16)
		discard(&w)
		return Writer{dir = INVALID, fd = win32.INVALID_HANDLE_VALUE}, "invalid file name"
	}

	fd, ok := create_temp_at(w.dir, &w.tmp, readable)
	if !ok {
		delete(leaf_utf16)
		discard(&w)
		return Writer{dir = INVALID, fd = win32.INVALID_HANDLE_VALUE},
			"cannot create temporary file"
	}
	w.fd = fd
	w.has_fd = true
	w.has_tmp = true
	w.leaf = leaf_utf16
	return w, ""
}

// Patch a streaming file's header before commit. Leaves the file length intact.
rewind_writer :: proc(w: ^Writer) -> bool {
	if w == nil || !w.has_fd || w.fd == nil || w.fd == win32.INVALID_HANDLE_VALUE {return false}
	return bool(win32.SetFilePointerEx(w.fd, 0, nil, win32.FILE_BEGIN))
}

write :: proc(w: ^Writer, data: []byte) -> bool {
	if w == nil || !w.has_fd || w.fd == nil || w.fd == win32.INVALID_HANDLE_VALUE {
		return false
	}
	for written := 0; written < len(data); {
		chunk := min(len(data) - written, MAX_IO_CHUNK)
		n: win32.DWORD
		if !win32.WriteFile(w.fd, raw_data(data[written:]), win32.DWORD(chunk), &n, nil) ||
		   n == 0 {
			return false
		}
		written += int(n)
	}
	return true
}

commit :: proc(w: ^Writer, replace := false) -> string {
	if w == nil ||
	   !w.has_fd ||
	   !w.has_tmp ||
	   !valid_dir(w.dir) ||
	   w.fd == nil ||
	   w.fd == win32.INVALID_HANDLE_VALUE ||
	   len(w.leaf) == 0 {
		return "writer not open"
	}
	defer discard(w)

	if !win32.FlushFileBuffers(w.fd) {
		return "incomplete write"
	}

	if !rename_handle_relative(w.fd, w.dir, w.leaf, replace) {
		return "cannot replace file" if replace else "file exists or cannot publish file"
	}

	w.has_tmp = false
	win32.CloseHandle(w.fd)
	w.fd = win32.INVALID_HANDLE_VALUE
	w.has_fd = false

	// The name is already committed. Best effort on Windows directory handles;
	// never report a post-commit rollback.
	sync_dir(w.dir)
	return ""
}

discard :: proc(w: ^Writer) {
	if w == nil {
		return
	}
	if w.has_fd {
		if w.fd != nil && w.fd != win32.INVALID_HANDLE_VALUE {
			if w.has_tmp {
				mark_handle_for_delete(w.fd)
				w.has_tmp = false
			}
			win32.CloseHandle(w.fd)
		}
		w.fd = win32.INVALID_HANDLE_VALUE
		w.has_fd = false
	}
	if w.has_tmp {
		if valid_dir(w.dir) {
			remove_leaf(w.dir, string(cstring(raw_data(w.tmp[:]))))
		}
		w.has_tmp = false
	}
	if w.owns_dir {
		close(w.dir)
		w.dir = INVALID
		w.owns_dir = false
	}
	if w.leaf != nil {
		delete(w.leaf)
		w.leaf = nil
	}
}

publish :: proc(path: string, data: []byte, replace := false) -> string {
	w, err := begin(path)
	if err != "" {
		return err
	}
	defer discard(&w)
	if !write(&w, data) {
		return "incomplete write"
	}
	return commit(&w, replace)
}

publish_leaf :: proc(dir: Directory, leaf: string, data: []byte, replace := false) -> string {
	if !valid_dir(dir) {
		return "invalid directory descriptor"
	}
	w, err := begin(leaf, dir)
	if err != "" {
		return err
	}
	defer discard(&w)
	if !write(&w, data) {
		return "incomplete write"
	}
	return commit(&w, replace)
}

remove_leaf :: proc(dir: Directory, leaf: string) {
	if !valid_dir(dir) || !plain_leaf(leaf) {
		return
	}
	h, status := nt_open_relative(
		dir,
		leaf,
		win32.DELETE | win32.FILE_READ_ATTRIBUTES | win32.SYNCHRONIZE,
		win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
		win32.FILE_OPEN,
		win32.FILE_NON_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT | FILE_SYNCHRONOUS_IO_NONALERT,
	)
	if !nt_success(status) {
		return
	}
	defer win32.CloseHandle(h)
	mark_handle_for_delete(h)
}

@(private = "file")
valid_dir :: proc(d: Directory) -> bool {
	return d > 0
}

@(private = "file")
dir_handle :: proc(d: Directory) -> win32.HANDLE {
	return win32.HANDLE(uintptr(d))
}

@(private = "file")
handle_to_dir :: proc(h: win32.HANDLE) -> Directory {
	if h == nil || h == win32.INVALID_HANDLE_VALUE {
		return INVALID
	}
	d := Directory(uintptr(h))
	if d <= 0 {
		return INVALID
	}
	return d
}

@(private = "file")
nt_success :: proc(status: win32.NTSTATUS) -> bool {
	return status >= 0
}

@(private = "file")
is_sep :: proc(b: byte) -> bool {
	return b == '/' || b == '\\'
}

@(private = "file")
is_ascii_alpha :: proc(b: byte) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
}

// Names written through NT handles must still be unambiguous when
// reopened via the familiar Win32 path APIs, including in Explorer.
plain_leaf :: proc(name: string) -> bool {
	if name == "" ||
	   name[len(name) - 1] == '.' ||
	   name[len(name) - 1] == ' ' ||
	   strings.contains_any(name, "/\\:\"<>|*?") {return false}
	for ch in transmute([]byte)name {if ch < 32 {return false}}
	base := name
	if dot := strings.index_byte(name, '.'); dot >= 0 {base = strings.trim_right(name[:dot], " ")}
	for reserved in ([]string{"NUL", "CON", "AUX", "PRN", "CONIN$", "CONOUT$"}) {
		if strings.equal_fold(base, reserved) {return false}
	}
	if len(base) >= 4 &&
	   (strings.equal_fold(base[:3], "COM") || strings.equal_fold(base[:3], "LPT")) {
		switch base[3:] {
		case "1", "2", "3", "4", "5", "6", "7", "8", "9", "¹", "²", "³":
			return false
		}
	}
	return true
}

@(private = "file")
root_prefix_len :: proc(s: string) -> int {
	n := len(s)
	// Extended-length or device drive prefix: \\?\C:\ or \\.\C:\
	if n >= 7 &&
	   (s[:4] == "\\\\?\\" || s[:4] == "\\\\.\\") &&
	   is_ascii_alpha(s[4]) &&
	   s[5] == ':' &&
	   is_sep(s[6]) {
		return 7
	}
	// Extended-length UNC prefix: \\?\UNC\server\share
	if n >= 8 && (s[:8] == "\\\\?\\UNC\\" || s[:8] == "\\\\?\\unc\\") {
		i := 8
		for i < n && !is_sep(s[i]) {
			i += 1
		}
		if i > 8 && i < n {
			i += 1
			share_start := i
			for i < n && !is_sep(s[i]) {
				i += 1
			}
			if i > share_start {
				return i
			}
		}
		return 8
	}
	// Drive letter root: C:\ or C:/
	if n >= 3 && is_ascii_alpha(s[0]) && s[1] == ':' && is_sep(s[2]) {
		return 3
	}
	// Drive-relative: C:...
	if n >= 2 && is_ascii_alpha(s[0]) && s[1] == ':' {
		return 2
	}
	// UNC prefix: \\server\share (only when non-separator server and share exist)
	if n >= 2 && is_sep(s[0]) && is_sep(s[1]) {
		if n > 2 && !is_sep(s[2]) {
			i := 2
			for i < n && !is_sep(s[i]) {
				i += 1
			}
			if i < n {
				i += 1
				share_start := i
				for i < n && !is_sep(s[i]) {
					i += 1
				}
				if i > share_start {
					return i
				}
			}
		}
		return 1
	}
	// Rooted single separator: / or \
	if n >= 1 && is_sep(s[0]) {
		return 1
	}
	return 0
}

@(private = "file")
split_parent_leaf :: proc(path: string) -> (string, string) {
	i := -1
	for k := len(path) - 1; k >= 0; k -= 1 {
		if is_sep(path[k]) {
			i = k
			break
		}
	}
	if i < 0 {
		return ".", path
	}
	min_len := root_prefix_len(path)
	if i + 1 < min_len {
		return path, ""
	}
	if i + 1 == min_len {
		return path[:i + 1], path[i + 1:]
	}
	return path[:i], path[i + 1:]
}

@(private = "file")
nt_set_information_file_fn :: proc() -> Nt_Set_Information_File_Proc {
	p := intrinsics.atomic_load(&g_nt_set_info)
	if p == nil {
		mod := win32.GetModuleHandleW(win32.L("ntdll.dll"))
		if mod != nil {
			p = win32.GetProcAddress(mod, "NtSetInformationFile")
			if p != nil {
				intrinsics.atomic_store(&g_nt_set_info, p)
			}
		}
	}
	return Nt_Set_Information_File_Proc(p)
}

@(private = "file")
rtl_dos_path_fns :: proc() -> (Rtl_Dos_Path_To_Nt_Path_Proc, Rtl_Free_Unicode_String_Proc) {
	p_to := intrinsics.atomic_load(&g_rtl_dos_to_nt)
	p_free := intrinsics.atomic_load(&g_rtl_free_us)
	if p_to == nil || p_free == nil {
		mod := win32.GetModuleHandleW(win32.L("ntdll.dll"))
		if mod != nil {
			if p_to == nil {
				p_to = win32.GetProcAddress(mod, "RtlDosPathNameToNtPathName_U_WithStatus")
				if p_to != nil {
					intrinsics.atomic_store(&g_rtl_dos_to_nt, p_to)
				}
			}
			if p_free == nil {
				p_free = win32.GetProcAddress(mod, "RtlFreeUnicodeString")
				if p_free != nil {
					intrinsics.atomic_store(&g_rtl_free_us, p_free)
				}
			}
		}
	}
	return Rtl_Dos_Path_To_Nt_Path_Proc(p_to), Rtl_Free_Unicode_String_Proc(p_free)
}

@(private = "file")
nt_open_path :: proc(
	path: string,
	desired_access: win32.ACCESS_MASK,
	share_access: win32.ULONG,
	disposition: win32.ULONG,
	options: win32.ULONG,
) -> (
	win32.HANDLE,
	win32.NTSTATUS,
) {
	to_nt, free_us := rtl_dos_path_fns()
	if to_nt == nil || free_us == nil {
		return win32.INVALID_HANDLE_VALUE, win32.NTSTATUS(transmute(i32)STATUS_NOT_SUPPORTED)
	}
	wide := win32.utf8_to_utf16_alloc(path, context.allocator)
	if len(wide) == 0 {
		delete(wide)
		return win32.INVALID_HANDLE_VALUE, win32.NTSTATUS(transmute(i32)STATUS_OBJECT_NAME_INVALID)
	}
	defer delete(wide)

	nt_name: win32.UNICODE_STRING
	conv_status := to_nt(win32.LPCWSTR(raw_data(wide)), &nt_name, nil, nil)
	if !nt_success(conv_status) {
		return win32.INVALID_HANDLE_VALUE, conv_status
	}
	defer free_us(&nt_name)

	oa := win32.OBJECT_ATTRIBUTES {
		Length     = size_of(win32.OBJECT_ATTRIBUTES),
		ObjectName = &nt_name,
		Attributes = OBJ_CASE_INSENSITIVE,
	}
	iosb: win32.IO_STATUS_BLOCK
	h: win32.HANDLE
	status := win32.NtCreateFile(
		&h,
		desired_access,
		&oa,
		&iosb,
		nil,
		win32.FILE_ATTRIBUTE_NORMAL,
		share_access,
		disposition,
		options,
		nil,
		0,
	)
	if !nt_success(status) {
		return win32.INVALID_HANDLE_VALUE, status
	}
	return h, status
}

@(private = "file")
nt_open_relative_utf16 :: proc(
	dir: Directory,
	leaf: []u16,
	desired_access: win32.ACCESS_MASK,
	share_access: win32.ULONG,
	disposition: win32.ULONG,
	options: win32.ULONG,
) -> (
	win32.HANDLE,
	win32.NTSTATUS,
) {
	byte_len := len(leaf) * size_of(u16)
	if byte_len == 0 || byte_len > int(max(u16)) - 2 {
		return win32.INVALID_HANDLE_VALUE, win32.NTSTATUS(transmute(i32)STATUS_OBJECT_NAME_INVALID)
	}
	us := win32.UNICODE_STRING {
		Length        = u16(byte_len),
		MaximumLength = u16(byte_len),
		Buffer        = raw_data(leaf),
	}
	oa := win32.OBJECT_ATTRIBUTES {
		Length        = size_of(win32.OBJECT_ATTRIBUTES),
		RootDirectory = dir_handle(dir),
		ObjectName    = &us,
		Attributes    = OBJ_CASE_INSENSITIVE,
	}
	iosb: win32.IO_STATUS_BLOCK
	h: win32.HANDLE
	status := win32.NtCreateFile(
		&h,
		desired_access,
		&oa,
		&iosb,
		nil,
		win32.FILE_ATTRIBUTE_NORMAL,
		share_access,
		disposition,
		options,
		nil,
		0,
	)
	if !nt_success(status) {
		return win32.INVALID_HANDLE_VALUE, status
	}
	return h, status
}

@(private = "file")
nt_open_relative :: proc(
	dir: Directory,
	leaf: string,
	desired_access: win32.ACCESS_MASK,
	share_access: win32.ULONG,
	disposition: win32.ULONG,
	options: win32.ULONG,
) -> (
	win32.HANDLE,
	win32.NTSTATUS,
) {
	wide := win32.utf8_to_utf16_alloc(leaf, context.allocator)
	if len(wide) == 0 {
		delete(wide)
		return win32.INVALID_HANDLE_VALUE, win32.NTSTATUS(transmute(i32)STATUS_OBJECT_NAME_INVALID)
	}
	defer delete(wide)
	return nt_open_relative_utf16(dir, wide, desired_access, share_access, disposition, options)
}

@(private = "file")
open_dir_mode :: proc(path: string, exclusive: bool) -> (Directory, string) {
	clean := clean_dir(path)
	if clean == "" || strings.contains(clean, "\x00") {
		return INVALID, "invalid directory path"
	}

	// Exclusive writer lock uses FILE_ADD_FILE (FILE_WRITE_DATA) without
	// FILE_SHARE_WRITE on the directory handle itself. Non-locking readers
	// (open_dir) request only list/traverse/attributes with full sharing, so
	// readers and one writer coexist while a second acquire gets
	// STATUS_SHARING_VIOLATION ("busy") within or across processes.
	access: win32.ACCESS_MASK =
		win32.FILE_LIST_DIRECTORY |
		win32.FILE_READ_ATTRIBUTES |
		win32.FILE_TRAVERSE |
		win32.SYNCHRONIZE
	share: win32.ULONG = win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE
	if exclusive {
		access |= win32.FILE_ADD_FILE
		share = win32.FILE_SHARE_READ | win32.FILE_SHARE_DELETE
	}

	h, status := nt_open_path(
		clean,
		access,
		share,
		win32.FILE_OPEN,
		FILE_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT | FILE_SYNCHRONOUS_IO_NONALERT,
	)
	if !nt_success(status) {
		switch u32(status) {
		case STATUS_SHARING_VIOLATION:
			return INVALID, "busy" if exclusive else "cannot open directory"
		case STATUS_STOPPED_ON_SYMLINK, STATUS_REPARSE_POINT_ENCOUNTERED:
			return INVALID, "directory is symlinked"
		case STATUS_OBJECT_NAME_NOT_FOUND,
		     STATUS_OBJECT_PATH_NOT_FOUND,
		     STATUS_NO_SUCH_FILE,
		     STATUS_DELETE_PENDING:
			return INVALID, "directory missing"
		case STATUS_NOT_A_DIRECTORY:
			return INVALID, "path is not a directory"
		case STATUS_ACCESS_DENIED, STATUS_PRIVILEGE_NOT_HELD, STATUS_MEDIA_WRITE_PROTECTED:
			return INVALID, "cannot access directory"
		case STATUS_OBJECT_NAME_INVALID, STATUS_OBJECT_PATH_INVALID, STATUS_OBJECT_PATH_SYNTAX_BAD:
			return INVALID, "invalid directory path"
		case:
			return INVALID, "cannot open directory"
		}
	}

	basic: win32.FILE_BASIC_INFO
	if !win32.GetFileInformationByHandleEx(h, .FileBasicInfo, &basic, size_of(basic)) {
		win32.CloseHandle(h)
		return INVALID, "cannot open directory"
	}
	if (basic.FileAttributes & win32.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		win32.CloseHandle(h)
		return INVALID, "directory is symlinked"
	}
	if (basic.FileAttributes & win32.FILE_ATTRIBUTE_DIRECTORY) == 0 {
		win32.CloseHandle(h)
		return INVALID, "path is not a directory"
	}

	d := handle_to_dir(h)
	if d == INVALID {
		win32.CloseHandle(h)
		return INVALID, "cannot open directory"
	}
	return d, ""
}

open_leaf_reader :: proc(
	dir: Directory,
	leaf: string,
	limit: int,
	visible_only := false,
) -> (
	Reader,
	string,
) {
	if !valid_dir(dir) {return {}, "invalid directory descriptor"}
	if !plain_leaf(leaf) {return {}, "invalid file name"}
	if limit < 1 {return {}, "invalid path"}
	h, status := nt_open_relative(
		dir,
		leaf,
		win32.FILE_READ_DATA | win32.FILE_READ_ATTRIBUTES | win32.SYNCHRONIZE,
		win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
		win32.FILE_OPEN,
		win32.FILE_NON_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT | FILE_SYNCHRONOUS_IO_NONALERT,
	)
	if !nt_success(status) {
		return {}, fmt.aprintf("cannot open %s", leaf)
	}
	return checked_reader(h, leaf, limit, visible_only)
}

@(private = "file")
checked_reader :: proc(
	h: win32.HANDLE,
	label: string,
	limit: int,
	visible_only := false,
) -> (
	Reader,
	string,
) {
	valid := false
	defer if !valid {win32.CloseHandle(h)}

	if win32.GetFileType(h) != win32.FILE_TYPE_DISK {
		return {}, fmt.aprintf("expected a regular file of 1..%d bytes: %s", limit, label)
	}

	basic: win32.FILE_BASIC_INFO
	if !win32.GetFileInformationByHandleEx(h, .FileBasicInfo, &basic, size_of(basic)) {
		return {}, fmt.aprintf("cannot open %s", label)
	}
	if (basic.FileAttributes & win32.FILE_ATTRIBUTE_REPARSE_POINT) != 0 ||
	   (visible_only && (basic.FileAttributes & win32.FILE_ATTRIBUTE_HIDDEN) != 0) {
		return {}, fmt.aprintf("cannot open %s", label)
	}
	if (basic.FileAttributes & (win32.FILE_ATTRIBUTE_DIRECTORY | win32.FILE_ATTRIBUTE_DEVICE)) !=
	   0 {
		return {}, fmt.aprintf("expected a regular file of 1..%d bytes: %s", limit, label)
	}

	std: win32.FILE_STANDARD_INFO
	if !win32.GetFileInformationByHandleEx(h, .FileStandardInfo, &std, size_of(std)) ||
	   bool(std.Directory) ||
	   i64(std.EndOfFile) <= 0 ||
	   i64(std.EndOfFile) > i64(limit) {
		return {}, fmt.aprintf("expected a regular file of 1..%d bytes: %s", limit, label)
	}

	valid = true
	return Reader{h, int(std.EndOfFile)}, ""
}

close_reader :: proc(r: ^Reader) {
	if r.size > 0 {win32.CloseHandle(r.fd)}
	r^ = {}
}

read_exact :: proc(r: ^Reader, offset: int, data: []byte) -> bool {
	if r.size <= 0 || offset < 0 || offset > r.size - len(data) {return false}
	if !win32.SetFilePointerEx(
		r.fd,
		win32.LARGE_INTEGER(offset),
		nil,
		win32.FILE_BEGIN,
	) {return false}
	for i := 0; i < len(data); {
		chunk := min(len(data) - i, MAX_IO_CHUNK)
		n: win32.DWORD
		if !win32.ReadFile(r.fd, raw_data(data[i:]), win32.DWORD(chunk), &n, nil) ||
		   n == 0 {return false}
		i += int(n)
	}
	return true
}

@(private)
read_all :: proc(r: ^Reader, allocator := context.allocator) -> ([]byte, string) {
	defer close_reader(r)
	data := make([]byte, r.size, allocator)
	if !read_exact(r, 0, data) {
		delete(data, allocator)
		return nil, "short file read"
	}
	return data, ""
}

@(private = "file")
create_temp_at :: proc(dir: Directory, buf: ^[28]byte, readable: bool) -> (win32.HANDLE, bool) {
	PREFIX :: ".sig-write-"
	hex := "0123456789abcdef"
	ACCESS ::
		win32.FILE_WRITE_DATA |
		win32.FILE_APPEND_DATA |
		win32.FILE_WRITE_ATTRIBUTES |
		win32.FILE_READ_ATTRIBUTES |
		win32.DELETE |
		win32.SYNCHRONIZE
	OPTIONS ::
		win32.FILE_NON_DIRECTORY_FILE | FILE_OPEN_REPARSE_POINT | FILE_SYNCHRONOUS_IO_NONALERT

	access := ACCESS
	if readable {access |= win32.FILE_READ_DATA}
	copy(buf[:len(PREFIX)], PREFIX)
	buf[len(buf) - 1] = 0
	name_utf16: [27]u16
	for i in 0 ..< len(PREFIX) {
		name_utf16[i] = u16(buf[i])
	}

	for _ in 0 ..< 64 {
		raw: [8]byte
		crypto.rand_bytes(raw[:])
		for b, i in raw {
			hi := hex[b >> 4]
			lo := hex[b & 0xf]
			buf[len(PREFIX) + 2 * i] = hi
			buf[len(PREFIX) + 2 * i + 1] = lo
			name_utf16[len(PREFIX) + 2 * i] = u16(hi)
			name_utf16[len(PREFIX) + 2 * i + 1] = u16(lo)
		}
		// ShareAccess = 0 keeps the in-progress temp file private while we
		// write, flush, and rename or delete it through this same handle.
		h, status := nt_open_relative_utf16(
			dir,
			name_utf16[:],
			access,
			0,
			win32.FILE_CREATE,
			OPTIONS,
		)
		if nt_success(status) {
			return h, true
		}
		if u32(status) != STATUS_OBJECT_NAME_COLLISION {
			return win32.INVALID_HANDLE_VALUE, false
		}
	}
	return win32.INVALID_HANDLE_VALUE, false
}

@(private = "file")
rename_sibling :: proc(
	set_info: Nt_Set_Information_File_Proc,
	h: win32.HANDLE,
	dir: Directory,
	info: ^FILE_RENAME_INFORMATION,
	size: win32.ULONG,
	kind: win32.FILE_INFORMATION_CLASS,
) -> win32.NTSTATUS {
	// Both names live in the same directory. With a validated single leaf,
	// a null root means the open file's own parent. Supplying a directory
	// here can make Windows reopen it for write and hit our own writer lock.
	info.root_directory = nil
	iosb: win32.IO_STATUS_BLOCK
	status := set_info(h, &iosb, info, size, kind)
	if u32(status) == STATUS_OBJECT_PATH_SYNTAX_BAD {
		// Wine 11 requires an explicit base for a relative name.
		info.root_directory = dir_handle(dir)
		iosb = {}
		status = set_info(h, &iosb, info, size, kind)
	}
	return status
}

@(private = "file")
rename_handle_relative :: proc(
	h: win32.HANDLE,
	dir: Directory,
	leaf: []u16,
	replace: bool,
) -> bool {
	set_info := nt_set_information_file_fn()
	if set_info == nil || len(leaf) == 0 {
		return false
	}

	name_bytes := len(leaf) * size_of(u16)
	total_bytes := size_of(FILE_RENAME_INFORMATION) + name_bytes
	words := (total_bytes + size_of(u64) - 1) / size_of(u64)
	buf := make([]u64, words, context.allocator)
	defer delete(buf)

	info := (^FILE_RENAME_INFORMATION)(raw_data(buf))
	info.file_name_length = win32.ULONG(name_bytes)
	dst := ([^]win32.WCHAR)(&info.file_name[0])[:len(leaf)]
	copy(dst, leaf)

	size := win32.ULONG(total_bytes)
	if replace {
		info.flags = FILE_RENAME_REPLACE_IF_EXISTS | FILE_RENAME_POSIX_SEMANTICS
		status := rename_sibling(set_info, h, dir, info, size, .FileRenameInformationEx)
		switch u32(status) {
		case STATUS_INVALID_PARAMETER, STATUS_INVALID_INFO_CLASS, STATUS_NOT_SUPPORTED:
		// Classic replacement on older Windows builds and file systems.
		case:
			return nt_success(status)
		}
	}
	info.flags = FILE_RENAME_REPLACE_IF_EXISTS if replace else 0
	return nt_success(rename_sibling(set_info, h, dir, info, size, .FileRenameInformation))
}

@(private = "file")
mark_handle_for_delete :: proc(h: win32.HANDLE) {
	set_info := nt_set_information_file_fn()
	if set_info == nil {
		return
	}
	iosb: win32.IO_STATUS_BLOCK
	disp_ex := FILE_DISPOSITION_INFORMATION_EX {
		flags = FILE_DISPOSITION_DELETE | FILE_DISPOSITION_POSIX_SEMANTICS,
	}
	status := set_info(h, &iosb, &disp_ex, size_of(disp_ex), .FileDispositionInformationEx)
	if nt_success(status) {
		return
	}
	switch u32(status) {
	case STATUS_INVALID_PARAMETER, STATUS_INVALID_INFO_CLASS, STATUS_NOT_SUPPORTED:
		disp := FILE_DISPOSITION_INFORMATION {
			delete_file = true,
		}
		iosb = {}
		set_info(h, &iosb, &disp, size_of(disp), .FileDispositionInformation)
	}
}
