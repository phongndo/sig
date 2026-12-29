#+build darwin, linux

package files

import "core:strings"
import "core:sys/posix"

create_child :: proc(dir: Directory, leaf: string) -> string {
	if dir < 0 {
		return "invalid directory descriptor"
	}
	if !child_leaf(leaf) {
		return "invalid directory name"
	}
	cleaf := strings.clone_to_cstring(leaf)
	defer delete(cleaf)
	DIR_MODE :: posix.mode_t{.IRUSR, .IWUSR, .IXUSR, .IRGRP, .IXGRP, .IROTH, .IXOTH}
	for {
		if posix.mkdirat(dir, cleaf, DIR_MODE) == .OK {
			return ""
		}
		#partial switch posix.errno() {
		case .EINTR:
			continue
		case .EEXIST:
			return "output directory already exists"
		case .EACCES, .EPERM:
			return "cannot create output directory"
		case .ENOENT:
			return "parent directory missing"
		case .ENOTDIR:
			return "parent path is not a directory"
		case:
			return "cannot create output directory"
		}
	}
}

remove_empty_child :: proc(dir: Directory, leaf: string) {
	if dir < 0 || !child_leaf(leaf) {
		return
	}
	cleaf := strings.clone_to_cstring(leaf)
	defer delete(cleaf)
	for {
		if posix.unlinkat(dir, cleaf, {.REMOVEDIR}) == .OK {
			return
		}
		if posix.errno() != .EINTR {
			return
		}
	}
}

sync_dir :: proc(dir: Directory) {
	if dir < 0 {
		return
	}
	for {
		if posix.fsync(dir) == .OK {
			return
		}
		if posix.errno() != .EINTR {
			return
		}
	}
}

@(private = "file")
child_leaf :: proc(name: string) -> bool {
	return name != "" && name != "." && name != ".." && !strings.contains_any(name, "/\\\x00")
}
