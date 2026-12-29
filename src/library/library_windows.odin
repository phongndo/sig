#+build windows

package library

import "../audio"
import "../files"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:slice"
import "core:strings"
import win32 "core:sys/windows"
import "core:unicode/utf8"

@(private)
Dir_Key :: struct {
	vol: u64,
	id:  [16]u8,
}

@(private = "file")
OBJ_CASE_INSENSITIVE :: win32.ULONG(0x00000040)
@(private = "file")
FILE_SYNCHRONOUS_IO_NONALERT :: win32.ULONG(0x00000020)
@(private = "file")
FILE_OPEN_REPARSE_POINT :: win32.ULONG(0x00200000)

@(private = "file")
STATUS_NO_SUCH_FILE :: u32(0xC000000F)
@(private = "file")
STATUS_ACCESS_DENIED :: u32(0xC0000022)
@(private = "file")
STATUS_OBJECT_NAME_INVALID :: u32(0xC0000033)
@(private = "file")
STATUS_OBJECT_NAME_NOT_FOUND :: u32(0xC0000034)
@(private = "file")
STATUS_OBJECT_PATH_NOT_FOUND :: u32(0xC000003A)
@(private = "file")
STATUS_DELETE_PENDING :: u32(0xC0000056)
@(private = "file")
STATUS_PRIVILEGE_NOT_HELD :: u32(0xC0000061)

@(private = "file")
FILE_FULL_DIR_INFO :: struct {
	NextEntryOffset: win32.ULONG,
	FileIndex:       win32.ULONG,
	CreationTime:    win32.LARGE_INTEGER,
	LastAccessTime:  win32.LARGE_INTEGER,
	LastWriteTime:   win32.LARGE_INTEGER,
	ChangeTime:      win32.LARGE_INTEGER,
	EndOfFile:       win32.LARGE_INTEGER,
	AllocationSize:  win32.LARGE_INTEGER,
	FileAttributes:  win32.ULONG,
	FileNameLength:  win32.ULONG,
	EaSize:          win32.ULONG,
	FileName:        [1]win32.WCHAR,
}
#assert(offset_of(FILE_FULL_DIR_INFO, NextEntryOffset) == 0)
#assert(offset_of(FILE_FULL_DIR_INFO, FileIndex) == 4)
#assert(offset_of(FILE_FULL_DIR_INFO, EndOfFile) == 40)
#assert(offset_of(FILE_FULL_DIR_INFO, FileAttributes) == 56)
#assert(offset_of(FILE_FULL_DIR_INFO, FileNameLength) == 60)
#assert(offset_of(FILE_FULL_DIR_INFO, EaSize) == 64)
#assert(offset_of(FILE_FULL_DIR_INFO, FileName) == 68)

@(private = "file")
Win_Dir_Item :: struct {
	name:  string,
	attrs: win32.DWORD,
	size:  i64,
}

@(private)
platform_default_root :: proc(caller_alloc, temp: mem.Allocator) -> string {
	for env_name in ([2]string{"USERPROFILE", "HOME"}) {
		if home, ok := os.lookup_env(env_name, temp); ok {
			clean_home := files.clean_dir(home)
			if valid_dir_arg(clean_home) {
				if is_sep(clean_home[len(clean_home) - 1]) {
					return fmt.aprintf(`%sMusic\Sig\Samples`, clean_home, allocator = caller_alloc)
				}
				return fmt.aprintf(`%s\Music\Sig\Samples`, clean_home, allocator = caller_alloc)
			}
		}
	}
	return ""
}

@(private)
split_parent_dir :: proc(cur: string) -> (parent, comp: string, ok: bool) {
	if cur == "" || cur == "." {
		return "", "", false
	}
	min_len := root_prefix_len(cur)
	if len(cur) <= min_len {
		return "", "", false
	}
	idx := -1
	for k := len(cur) - 1; k >= 0; k -= 1 {
		if is_sep(cur[k]) {
			idx = k
			break
		}
	}
	if idx < 0 {
		if min_len > 0 {
			return "", "", false
		}
		return ".", cur, true
	}
	if idx < min_len {
		if idx + 1 == min_len {
			return cur[:min_len], cur[min_len:], true
		}
		return "", "", false
	}
	return files.clean_dir(cur[:idx]), cur[idx + 1:], true
}

@(private)
valid_root_component :: proc(comp: string) -> bool {
	return comp != "" && comp != "." && comp != ".." && !strings.contains_any(comp, "/\\:\x00")
}

@(private)
open_existing_dir :: proc(
	clean_root: string,
) -> (
	fd: files.Directory,
	missing: bool,
	err: string,
) {
	opened, open_err := files.open_dir(clean_root)
	if open_err == "" {
		return opened, false, ""
	}
	// If NtCreateFile with FILE_DIRECTORY_FILE reported a file-targeted or
	// dangling reparse point as not-a-directory, classify it as symlinked.
	if open_err == "path is not a directory" && path_is_reparse_point(clean_root) {
		return files.INVALID, false, "library directory is symlinked"
	}
	switch open_err {
	case "directory is symlinked":
		return files.INVALID, false, "library directory is symlinked"
	case "directory missing":
		return files.INVALID, true, "library directory missing"
	case "path is not a directory":
		return files.INVALID, false, "library path is not a directory"
	case "cannot access directory":
		return files.INVALID, false, "cannot access library directory"
	case "invalid directory path":
		return files.INVALID, false, "invalid library directory"
	}
	return files.INVALID, false, "cannot open library directory"
}

@(private)
dir_identity :: proc(fd: files.Directory) -> (Dir_Key, bool) {
	if fd == files.INVALID {
		return {}, false
	}
	h := dir_handle(fd)
	basic: win32.FILE_BASIC_INFO
	if !win32.GetFileInformationByHandleEx(h, .FileBasicInfo, &basic, size_of(basic)) ||
	   (basic.FileAttributes & win32.FILE_ATTRIBUTE_DIRECTORY) == 0 ||
	   (basic.FileAttributes & win32.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		return {}, false
	}

	fid: win32.FILE_ID_INFO
	if win32.GetFileInformationByHandleEx(h, .FileIdInfo, &fid, size_of(fid)) {
		return Dir_Key {
				vol = u64(fid.VolumeSerialNumber),
				id = transmute([16]u8)fid.FileId.Identifier,
			},
			true
	}

	info: win32.BY_HANDLE_FILE_INFORMATION
	if !win32.GetFileInformationByHandle(h, &info) {
		return {}, false
	}
	key := Dir_Key {
		vol = u64(info.dwVolumeSerialNumber),
	}
	hi := info.nFileIndexHigh
	lo := info.nFileIndexLow
	key.id[0] = byte(lo)
	key.id[1] = byte(lo >> 8)
	key.id[2] = byte(lo >> 16)
	key.id[3] = byte(lo >> 24)
	key.id[4] = byte(hi)
	key.id[5] = byte(hi >> 8)
	key.id[6] = byte(hi >> 16)
	key.id[7] = byte(hi >> 24)
	return key, true
}

// Descriptor-relative directory walk using GetFileInformationByHandleEx on the
// already-opened directory handle. Takes ownership of dir_fd and closes it.
@(private)
walk_dir :: proc(st: ^Scan_State, dir_fd: files.Directory, rel_prefix: string, depth: int) {
	defer files.close(dir_fd)

	h := dir_handle(dir_fd)
	// Keep one page per recursion level instead of retaining 16 KiB per
	// visited folder in the scan arena until the end of a large search.
	buf: [2048]u64
	buf_bytes := ([^]byte)(raw_data(buf[:]))
	buf_len := len(buf) * size_of(u64)

	items := make([dynamic]Win_Dir_Item, 0, 16, st.temp)
	first := true
	for {
		info_class :=
			win32.FILE_INFO_BY_HANDLE_CLASS.FileFullDirectoryRestartInfo if first else .FileFullDirectoryInfo
		first = false
		if !win32.GetFileInformationByHandleEx(
			h,
			info_class,
			raw_data(buf[:]),
			win32.DWORD(buf_len),
		) {
			code := win32.GetLastError()
			if code != win32.ERROR_NO_MORE_FILES && code != win32.ERROR_FILE_NOT_FOUND {
				st.skipped += 1
			}
			break
		}

		offset := 0
		hit_limit := false
		for offset + int(offset_of(FILE_FULL_DIR_INFO, FileName)) <= buf_len {
			entry := (^FILE_FULL_DIR_INFO)(buf_bytes[offset:])
			name_bytes := int(entry.FileNameLength)
			name_start := offset + int(offset_of(FILE_FULL_DIR_INFO, FileName))
			if name_bytes < 0 || name_bytes % 2 != 0 || name_start + name_bytes > buf_len {
				break
			}
			wchars := ([^]u16)(&entry.FileName[0])[:name_bytes / 2]
			name, conv_err := win32.utf16_to_utf8(wchars, st.temp)
			if conv_err != nil {
				if st.scanned >= MAX_SCANNED {
					st.truncated = true
					hit_limit = true
					break
				}
				st.scanned += 1
				st.skipped += 1
			} else if name != "." && name != ".." {
				if st.scanned >= MAX_SCANNED {
					st.truncated = true
					hit_limit = true
					break
				}
				st.scanned += 1
				append(
					&items,
					Win_Dir_Item {
						name = name,
						attrs = entry.FileAttributes,
						size = i64(entry.EndOfFile),
					},
				)
			}
			if entry.NextEntryOffset == 0 {
				break
			}
			next_off := offset + int(entry.NextEntryOffset)
			if next_off <= offset || next_off > buf_len {
				break
			}
			offset = next_off
		}
		if hit_limit {
			break
		}
	}

	slice.sort_by(items[:], proc(a, b: Win_Dir_Item) -> bool {return a.name < b.name})

	for item in items {
		if st.hit_entry_limit {
			return
		}
		if strings.has_prefix(item.name, ".") || (item.attrs & win32.FILE_ATTRIBUTE_HIDDEN) != 0 {
			st.skipped += 1
			continue
		}
		if len(item.name) > 255 || !utf8.valid_string(item.name) || !files.plain_leaf(item.name) {
			st.skipped += 1
			continue
		}
		if (item.attrs & win32.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
			st.skipped += 1
			continue
		}

		if (item.attrs & win32.FILE_ATTRIBUTE_DIRECTORY) != 0 {
			if depth >= MAX_DEPTH {
				st.truncated = true
				st.skipped += 1
				continue
			}
			sub_fd := files.directory_child(dir_fd, item.name)
			if sub_fd == files.INVALID {
				st.skipped += 1
				continue
			}
			sub_key, ok := dir_identity(sub_fd)
			if !ok || sub_key in st.visited {
				files.close(sub_fd)
				st.skipped += 1
				continue
			}
			st.visited[sub_key] = true
			sub_prefix :=
				item.name if rel_prefix == "" else fmt.aprintf("%s/%s", rel_prefix, item.name, allocator = st.temp)
			walk_dir(st, sub_fd, sub_prefix, depth + 1)
			continue
		}

		if (item.attrs & win32.FILE_ATTRIBUTE_DEVICE) != 0 {
			st.skipped += 1
			continue
		}
		if !is_wav_name(item.name) {
			st.skipped += 1
			continue
		}
		if item.size < 0 || item.size > i64(audio.MAX_FILE_BYTES) {
			st.skipped += 1
			continue
		}

		if len(st.entries) >= MAX_ENTRIES {
			st.truncated = true
			st.hit_entry_limit = true
			return
		}
		rel_path :=
			item.name if rel_prefix == "" else fmt.aprintf("%s/%s", rel_prefix, item.name, allocator = st.temp)
		append(&st.entries, Entry{path = rel_path, bytes = int(item.size)})
	}
}

@(private)
check_leaf_absent :: proc(dir: files.Directory, leaf: string) -> string {
	attrs, _, _, status, ok := nt_stat_relative(dir, leaf)
	if !ok {
		if is_missing_status(status) {
			return ""
		}
		return "cannot inspect sample destination"
	}
	if (attrs & win32.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		return "sample path is symlinked"
	}
	return "sample already exists"
}

@(private)
diagnose_child_dir_error :: proc(parent: files.Directory, comp: string) -> string {
	attrs, _, _, status, ok := nt_stat_relative(parent, comp)
	if !ok {
		if is_missing_status(status) {
			return "subdirectory missing"
		}
		if is_access_status(status) {
			return "cannot access subdirectory"
		}
		return "cannot open subdirectory"
	}
	if (attrs & win32.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		return "directory is symlinked"
	}
	if (attrs & win32.FILE_ATTRIBUTE_DIRECTORY) == 0 {
		return "path component is not a directory"
	}
	return "cannot open subdirectory"
}

@(private)
diagnose_leaf_read_error :: proc(dir: files.Directory, leaf: string) -> string {
	attrs, size, file_type, status, ok := nt_stat_relative(dir, leaf)
	if !ok {
		if is_missing_status(status) {
			return "sample missing"
		}
		if is_access_status(status) {
			return "cannot access sample"
		}
		return "cannot read sample"
	}
	if (attrs & win32.FILE_ATTRIBUTE_REPARSE_POINT) != 0 {
		return "sample path is symlinked"
	}
	if file_type != win32.FILE_TYPE_DISK ||
	   (attrs & (win32.FILE_ATTRIBUTE_DIRECTORY | win32.FILE_ATTRIBUTE_DEVICE)) != 0 {
		return "sample is not a regular file"
	}
	if size <= 0 {
		return "sample file is empty"
	}
	if size > i64(audio.MAX_FILE_BYTES) {
		return "WAV exceeds 16 MiB"
	}
	return "cannot read sample"
}

@(private = "file")
dir_handle :: proc(d: files.Directory) -> win32.HANDLE {
	return win32.HANDLE(uintptr(d))
}

@(private = "file")
nt_stat_relative :: proc(
	dir: files.Directory,
	leaf: string,
) -> (
	attrs: win32.DWORD,
	size: i64,
	file_type: win32.DWORD,
	status: win32.NTSTATUS,
	ok: bool,
) {
	wide := win32.utf8_to_utf16_alloc(leaf, context.allocator)
	byte_len := len(wide) * size_of(u16)
	if byte_len == 0 || byte_len > int(max(u16)) - 2 {
		return 0, 0, 0, win32.NTSTATUS(transmute(i32)STATUS_OBJECT_NAME_INVALID), false
	}

	us := win32.UNICODE_STRING {
		Length        = u16(byte_len),
		MaximumLength = u16(byte_len),
		Buffer        = raw_data(wide),
	}
	oa := win32.OBJECT_ATTRIBUTES {
		Length        = size_of(win32.OBJECT_ATTRIBUTES),
		RootDirectory = dir_handle(dir),
		ObjectName    = &us,
		Attributes    = OBJ_CASE_INSENSITIVE,
	}
	iosb: win32.IO_STATUS_BLOCK
	h: win32.HANDLE
	status = win32.NtCreateFile(
		&h,
		win32.FILE_READ_ATTRIBUTES | win32.SYNCHRONIZE,
		&oa,
		&iosb,
		nil,
		0,
		win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
		win32.FILE_OPEN,
		FILE_OPEN_REPARSE_POINT | FILE_SYNCHRONOUS_IO_NONALERT,
		nil,
		0,
	)
	if status < 0 {
		return 0, 0, 0, status, false
	}
	defer win32.CloseHandle(h)

	basic: win32.FILE_BASIC_INFO
	if !win32.GetFileInformationByHandleEx(h, .FileBasicInfo, &basic, size_of(basic)) {
		return 0, 0, 0, win32.NTSTATUS(transmute(i32)STATUS_ACCESS_DENIED), false
	}
	std: win32.FILE_STANDARD_INFO
	if win32.GetFileInformationByHandleEx(h, .FileStandardInfo, &std, size_of(std)) {
		size = i64(std.EndOfFile)
	}
	return basic.FileAttributes, size, win32.GetFileType(h), status, true
}

@(private = "file")
path_is_reparse_point :: proc(path: string) -> bool {
	wpath := win32.utf8_to_wstring(path, context.allocator)
	h := win32.CreateFileW(
		wpath,
		win32.FILE_READ_ATTRIBUTES,
		win32.FILE_SHARE_READ | win32.FILE_SHARE_WRITE | win32.FILE_SHARE_DELETE,
		nil,
		win32.OPEN_EXISTING,
		win32.FILE_FLAG_BACKUP_SEMANTICS | win32.FILE_FLAG_OPEN_REPARSE_POINT,
		nil,
	)
	if h == win32.INVALID_HANDLE_VALUE {
		return false
	}
	defer win32.CloseHandle(h)
	basic: win32.FILE_BASIC_INFO
	if !win32.GetFileInformationByHandleEx(h, .FileBasicInfo, &basic, size_of(basic)) {
		return false
	}
	return (basic.FileAttributes & win32.FILE_ATTRIBUTE_REPARSE_POINT) != 0
}

@(private = "file")
is_missing_status :: proc(status: win32.NTSTATUS) -> bool {
	switch u32(status) {
	case STATUS_OBJECT_NAME_NOT_FOUND,
	     STATUS_OBJECT_PATH_NOT_FOUND,
	     STATUS_NO_SUCH_FILE,
	     STATUS_DELETE_PENDING:
		return true
	}
	return false
}

@(private = "file")
is_access_status :: proc(status: win32.NTSTATUS) -> bool {
	switch u32(status) {
	case STATUS_ACCESS_DENIED, STATUS_PRIVILEGE_NOT_HELD:
		return true
	}
	return false
}

@(private = "file")
is_sep :: proc(b: byte) -> bool {
	return b == '/' || b == '\\'
}

@(private = "file")
is_ascii_alpha :: proc(b: byte) -> bool {
	return (b >= 'a' && b <= 'z') || (b >= 'A' && b <= 'Z')
}

@(private = "file")
root_prefix_len :: proc(s: string) -> int {
	n := len(s)
	if n >= 7 &&
	   (s[:4] == `\\?\` || s[:4] == `\\.\`) &&
	   is_ascii_alpha(s[4]) &&
	   s[5] == ':' &&
	   is_sep(s[6]) {
		return 7
	}
	if n >= 8 && (s[:8] == `\\?\UNC\` || s[:8] == `\\?\unc\`) {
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
	if n >= 3 && is_ascii_alpha(s[0]) && s[1] == ':' && is_sep(s[2]) {
		return 3
	}
	if n >= 2 && is_ascii_alpha(s[0]) && s[1] == ':' {
		return 2
	}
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
	if n >= 1 && is_sep(s[0]) {
		return 1
	}
	return 0
}
