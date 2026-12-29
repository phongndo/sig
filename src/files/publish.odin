package files

LEAF_CHANGED :: "file changed before replacement"

commit :: proc(w: ^Writer, replace := false) -> string {
	return finish(w, replace, "", nil)
}

// A nonempty expected version pins a prior read across long work, such
// as copying a recording. The platform checks it after syncing the new
// file and immediately before the atomic rename. The caller still needs
// the writer lock. No pathname API can exclude an uncooperative rename
// in the interval between the last check and the rename.
publish_leaf :: proc(
	dir: Directory,
	leaf: string,
	data: []byte,
	replace := false,
	expected: []byte = nil,
) -> string {
	if dir == INVALID {return "invalid directory descriptor"}
	if !replace && len(expected) > 0 {return "file condition requires replacement"}
	w, err := begin(leaf, dir)
	if err != "" {return err}
	defer discard(&w)
	if !write(&w, data) {return "incomplete write"}
	return finish(&w, replace, leaf, expected)
}

@(private)
still_matches :: proc(dir: Directory, leaf: string, expected: []byte) -> bool {
	r, err := open_leaf_reader(dir, leaf, len(expected))
	if err != "" {return false}
	defer close_reader(&r)
	if r.size != len(expected) {return false}
	stamp, valid := reader_stamp(&r)
	if !valid {return false}
	buf: [32 * 1024]byte
	for offset := 0; offset < r.size; offset += len(buf) {
		n := min(len(buf), r.size - offset)
		if !read_exact(&r, offset, buf[:n]) ||
		   string(buf[:n]) != string(expected[offset:offset + n]) {return false}
	}
	// The original handle can outlive its name. Check that the current
	// directory entry still points to the same, unchanged file.
	check, why := open_leaf_reader(dir, leaf, r.size)
	if why != "" {return false}
	defer close_reader(&check)
	now, ok := reader_stamp(&check)
	return ok && stamp == now
}
