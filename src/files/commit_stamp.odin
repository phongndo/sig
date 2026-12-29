package files

// Inspect an uncommitted file opened with readable = true. The writer
// owns the descriptor. Finish writing first, never close the borrowed
// reader, and stop reading before commit or discard.
borrow_staged :: proc(w: ^Writer, size: int) -> (Reader, Reader_Stamp, bool) {
	if w == nil || !w.has_fd || !w.has_tmp {return {}, {}, false}
	r := Reader {
		fd   = w.fd,
		size = size,
	}
	stamp, ok := reader_stamp(&r)
	return r, stamp, ok
}

// Publish a regular file in a caller-owned directory. The stamp belongs to
// the committed leaf, and is zero if its identity could not be verified.
// Failure to obtain a stamp never rolls back a completed recording.
commit_stamped :: proc(w: ^Writer, leaf: string, size: int) -> (Reader_Stamp, string) {
	if w == nil ||
	   !w.has_fd ||
	   w.owns_dir {return {}, "expected an open writer in a pinned directory"}
	dir := w.dir
	writer := Reader {
		fd   = w.fd,
		size = size,
	}
	before, valid := reader_stamp(&writer)
	if err := commit(w); err != "" {return {}, err}
	if !valid {return {}, ""}

	r, why := open_leaf_reader(dir, leaf, size)
	if why != "" {return {}, ""}
	defer close_reader(&r)
	after, ok := reader_stamp(&r)
	if !ok || before.size != after.size {return {}, ""}
	// Publication changes ctime on POSIX. Windows can defer timestamps
	// until the last write handle closes. Compare the stable file identity
	// here, then use the full post-commit stamp for subsequent reads.
	when ODIN_OS == .Windows {
		if before.id.FileId.Identifier == {} || before.id != after.id {return {}, ""}
	} else {
		if before.inode == 0 ||
		   before.device != after.device ||
		   before.inode != after.inode ||
		   before.modified != after.modified {return {}, ""}
	}
	return after, ""
}
