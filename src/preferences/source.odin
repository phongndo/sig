// Per-user code has the same ownership and regular-file checks as device
// settings. Never search the project or the process working directory.
package preferences

import "../files"
import "core:crypto/sha2"
import "core:fmt"
import "core:strings"

CONFIG_FILE :: "config.lua"

source_path :: proc(dir: string) -> string {
	if dir == "" {return ""}
	when ODIN_OS == .Windows {
		return fmt.aprintf("%s\\%s", dir, CONFIG_FILE)
	} else {
		return fmt.aprintf("%s/%s", dir, CONFIG_FILE)
	}
}

// Content identity also namespaces mutable UI state. Reinstalling a file
// restores the tweaks from that exact version, without rewriting Lua.
source_revision :: proc(data: []byte) -> string {
	h: sha2.Context_256
	sha2.init_256(&h)
	sha2.update(&h, data)
	digest: [sha2.DIGEST_SIZE_256]byte
	sha2.final(&h, digest[:])
	hex := "0123456789abcdef"
	out: [2 * sha2.DIGEST_SIZE_256]byte
	for b, i in digest {
		out[2 * i] = hex[b >> 4]
		out[2 * i + 1] = hex[b & 15]
	}
	return strings.clone(string(out[:]))
}

@(private)
read_source_at :: proc(dir: string, fd: files.Directory, limit: int) -> ([]byte, string, string) {
	exists, why := settings_regular(dir, fd, CONFIG_FILE)
	if why != "" || !exists {return nil, "none", why}
	data, err := files.read_leaf(fd, CONFIG_FILE, limit)
	if err != "" {return nil, "", "cannot read config.lua within the size limit"}
	return data, source_revision(data), ""
}

read_source :: proc(dir: string, limit: int) -> ([]byte, string, string) {
	if dir == "" {return nil, "none", ""}
	fd, err := settings_open(dir, false)
	if err != "" || fd == files.INVALID {return nil, "none", err}
	defer files.close(fd)
	return read_source_at(dir, fd, limit)
}

// Compare the caller's observed revision while holding the directory writer
// lock. The source must already have passed the full configuration compiler.
publish_source :: proc(
	dir: string,
	data: []byte,
	expected: string,
	limit: int,
) -> (
	string,
	string,
) {
	if dir == "" {return "", "no user configuration directory available"}
	if len(data) == 0 || len(data) > limit {return "", "invalid configuration size"}
	fd, err := settings_open(dir, true)
	if err != "" {return "", err}
	defer files.close(fd)
	current, rev, why := read_source_at(dir, fd, limit)
	defer delete(current)
	if why != "" {return rev, why}
	if expected !=
	   rev {return rev, "config.lua has changed. Inspect its revision before replacing it."}
	if string(current) == string(data) {return rev, ""}
	if !files.matches(fd, dir) {return rev, "configuration directory changed"}
	if problem := files.publish_leaf(fd, CONFIG_FILE, data, rev != "none");
	   problem != "" {return rev, problem}
	if rev != "none" {delete(rev)}
	return source_revision(data), ""
}
