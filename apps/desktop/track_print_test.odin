package main

import "../../src/api"
import "../../src/audio"
import "../../src/files"
import "../../src/model"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

// Deliberately larger than an in-memory sample, with a partial final chunk.
// Two unequal channels and a sequence number expose dropped or repeated data.
@(private = "file")
write_print_input :: proc(path: string, frames: int) -> bool {
	w, err := files.begin(path)
	if err != "" {return false}
	defer files.discard(&w)
	h := audio.header(RATE, 2, frames)
	if !files.write(&w, h[:]) {return false}
	tile: [65536]byte
	for i := 0; i < 4 * frames; i += len(tile) {
		index := i / len(tile)
		tile[0], tile[1], tile[2], tile[3] = byte(index), byte(index >> 8), 73, 16
		if !files.write(&w, tile[:min(len(tile), 4 * frames - i)]) {return false}
	}
	return files.commit(&w) == ""
}

@(test)
track_print_file :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	dir, err := os.mkdir_temp("", "sig-track-print-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(dir)
	root := fmt.aprintf("%s/One 水.sigproj", dir)
	src := fmt.aprintf("%s/output.wav", dir)
	manifest := fmt.aprintf("%s/project.json", root)
	renders := fmt.aprintf("%s/renders", root)
	_, ok := api.call(root, "new", transmute([]byte)string(`{"name":"Print"}`), "desktop")
	if !testing.expect(t, ok) {return}
	info, why := os.lstat(manifest, context.allocator)
	if !testing.expect(t, why == nil) {return}
	original, problem := files.read(manifest, 1 << 20)
	if !testing.expect_value(t, problem, "") {return}
	PLUG :: "../Drum bus / Écho.wav"
	FRAMES :: audio.MAX_FILE_BYTES / 4 + 1
	if !testing.expect(t, write_print_input(src, FRAMES)) {return}
	base := new(Snapshot)
	base.validated.manifest = original
	job := Plugin_Job {
		base = base,
		root = root,
		output = src,
		filename = PLUG,
		inode = info.inode,
		modified = info.modification_time,
		reply = {sample_rate = RATE, rendered_frames = FRAMES},
	}
	for i in 0 ..< 8 {
		bad := job
		switch i {
		case 0:
			bad.cancel = true
		case 1:
			bad.revision = 1
		case 2:
			bad.reply.sample_rate = 44100
		case 3:
			bad.reply.rendered_frames -= 1
		case 4:
			bad.reply.rendered_frames += 1
		case 5:
			bad.inode += 1
		case 6:
		case 7:
			// Same revision and timestamps, different validated document.
			bad.base = new(Snapshot)
			bad.base.validated.manifest = transmute([]byte)string("other")
		}
		locked := files.INVALID
		if i == 6 {
			locked, problem = files.acquire(root)
			if !testing.expect_value(t, problem, "") {return}
		}
		saved, msg := publish_track_print(&bad)
		if locked != files.INVALID {files.close(locked)}
		testing.expect(t, msg != "" && saved == "", fmt.tprintf("accepted bad request %d", i))
	}
	invalid := fmt.aprintf("%s/malformed.wav", dir)
	short := audio.header(44100, 2, 1)
	zeros: [48]byte
	copy(zeros[:], short[:])
	if !testing.expect(t, os.write_entire_file(invalid, zeros[:]) == nil) {return}
	broken := job
	broken.output, broken.reply.rendered_frames = invalid, 1
	_, malformed := publish_track_print(&broken)
	testing.expect(t, malformed != "")
	empty, dir_err := os.read_directory_by_path(renders, 2, context.allocator)
	testing.expect(t, len(empty) == 0 && dir_err == nil)

	saved, msg := publish_track_print(&job)
	if !testing.expect_value(t, msg, "") {return}
	if !testing.expect(
		t,
		strings.has_prefix(saved, "renders/drum-bus-cho-r0-") && strings.has_suffix(saved, ".wav"),
	) {return}
	testing.expect(t, model.valid_id(saved[len("renders/"):len(saved) - 4]))
	out, e := files.open_reader(fmt.aprintf("%s/%s", root, saved), 44 + FRAMES * 4)
	if !testing.expect_value(t, e, "") {return}
	defer files.close_reader(&out)
	testing.expect_value(t, out.size, 44 + FRAMES * 4)
	header: [44]byte
	testing.expect(
		t,
		files.read_exact(&out, 0, header[:]) && header == audio.header(RATE, 2, FRAMES),
	)
	for index in 0 ..= 256 {
		tag: [4]byte
		testing.expect(
			t,
			files.read_exact(&out, 44 + index * 65536, tag[:]) &&
			tag == [4]byte{byte(index), byte(index >> 8), 73, 16},
		)
	}
	after, read_err := files.read(manifest, 1 << 20)
	testing.expect(t, read_err == "" && string(after) == string(original))
	// Replacing even an identical manifest invalidates the open editor view.
	if !testing.expect_value(t, files.publish(manifest, original, true), "") {return}
	_, stale := publish_track_print(&job)
	testing.expect(t, stale != "")
	list, final_err := os.read_directory_by_path(renders, 2, context.allocator)
	testing.expect(t, len(list) == 1 && final_err == nil)
}
