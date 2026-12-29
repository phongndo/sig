package main

import "../../src/audio"
import "../../src/files"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"

// A printable name never provides a path. Leave room for the revision and
// timestamp within the same 64-byte ID limit used by the ordinary exporter.
@(private = "file")
print_name :: proc(filename: string, revision: int) -> string {
	stem := strings.trim_suffix(filename, ".wav")
	name: [22]byte
	n := 0
	space := false
	for r in stem {
		c := r
		if n == len(name) {break}
		if 'A' <= c && c <= 'Z' {c += 'a' - 'A'}
		if 'a' <= c && c <= 'z' || '0' <= c && c <= '9' {
			if space && n + 1 < len(name) {
				name[n] = '-'
				n += 1
			}
			name[n] = byte(c)
			n += 1
			space = false
		} else if n > 0 {
			space = true
		}
	}
	base := string(name[:n]) if n > 0 else "track"
	return fmt.aprintf("%s-r%d-%d.wav", base, revision, time.to_unix_nanoseconds(time.now()))
}

// Runs on the plug-in job's arena. A long print is never loaded as a
// project sample. Hold a read handle and stream into a new private sibling
// file. Only take the project lock to revalidate the head and publish.
@(private)
publish_track_print :: proc(job: ^Plugin_Job) -> (saved, why: string) {
	if sync.atomic_load(&job.cancel) {return "", "Cancelled"}
	if job.base == nil ||
	   job.base.revision != job.revision ||
	   len(job.base.validated.manifest) == 0 {
		return "", "Missing source revision"
	}
	root, staged := job.root, job.output
	rate, frames := job.reply.sample_rate, job.reply.rendered_frames
	expected := job.base.validated.manifest
	if rate != RATE || frames < 1 || frames > rate * 600 {
		return "", "Invalid track print duration or sample rate"
	}
	src, open_err := files.open_reader(staged, 44 + frames * 4)
	if open_err != "" {return "", "Cannot open staged track print"}
	defer files.close_reader(&src)
	header: [44]byte
	if src.size != 44 + frames * 4 ||
	   !files.read_exact(&src, 0, header[:]) ||
	   header != audio.header(rate, 2, frames) {return "", "Invalid stereo track print"}

	manifest := fmt.aprintf("%s/project.json", root)
	changed :: "Project changed. Reopen Plug-ins to print this track."
	same_file :: proc(path: string, inode: u128, modified: time.Time) -> bool {
		info, err := os.lstat(path, context.temp_allocator)
		return err == nil && info.inode == inode && info.modification_time == modified
	}
	if !same_file(manifest, job.inode, job.modified) {return "", changed}
	dir := files.subdir(root, "renders")
	if dir == files.INVALID {return "", "Cannot open project renders folder"}
	defer files.close(dir)
	leaf := print_name(job.filename, job.revision)
	dest, begin_err := files.begin(leaf, dir)
	if begin_err != "" {return "", begin_err}
	defer files.discard(&dest)
	if !files.write(&dest, header[:]) {return "", "Cannot write track print header"}
	buf: [64 * 1024]byte
	for offset := len(header); offset < src.size; {
		if sync.atomic_load(&job.cancel) {return "", "Cancelled"}
		block := buf[:min(src.size - offset, len(buf))]
		if !files.read_exact(&src, offset, block) || !files.write(&dest, block) {
			return "", "Cannot copy track audio"
		}
		offset += len(block)
	}

	lock, busy := files.acquire(root)
	if busy != "" {return "", "Cannot lock project. Try printing again."}
	defer files.close(lock)
	current, read_err := files.read_leaf(lock, "project.json", len(expected))
	if read_err != "" ||
	   string(current) != string(expected) ||
	   !files.matches(lock, root) ||
	   !files.matches(dir, fmt.tprintf("%s/renders", root)) ||
	   !same_file(manifest, job.inode, job.modified) {return "", changed}
	if sync.atomic_load(&job.cancel) {return "", "Cancelled"}
	if job.place_lane || job.source_print {
		// Only the file we just published may be placed automatically.
		stamp, problem := files.commit_stamped(&dest, leaf, src.size)
		if problem != "" {return "", problem}
		job.printed_stamp = stamp
	} else if problem := files.commit(&dest); problem != "" {return "", problem}
	return fmt.aprintf("renders/%s", leaf), ""
}
