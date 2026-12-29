package audio_tests

import "../../src/audio"
import "../../src/files"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

@(test)
recording_stamp_before_publication :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	root, err := os.mkdir_temp("", "sig-record-copy-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	dir, problem := files.open_dir(root)
	if !testing.expect_value(t, problem, "") {return}
	defer files.close(dir)
	frames :: 2048
	wav: [44 + frames * 4]byte
	header := audio.header(48000, 2, frames)
	copy(wav[:], header[:])
	if !testing.expect_value(t, files.publish_leaf(dir, "take.wav", wav[:]), "") {return}
	r, why := files.open_leaf_reader(dir, "take.wav", len(wav))
	if !testing.expect_value(t, why, "") {return}
	defer files.close_reader(&r)
	// The correct copy must still be able to claim the destination name
	// after a mismatch on the final stamp check.
	stamp, ok := files.reader_stamp(&r)
	if !testing.expect(t, ok) {return}
	stale := stamp
	stale.size -= 1
	_, mismatch := audio.copy_project_wave(
		&r,
		dir,
		"asset.wav",
		(frames + 1) * size_of([2]f32),
		&stale,
	)
	testing.expect_value(t, mismatch, "recorded WAV changed during placement")
	got, issue := audio.copy_project_wave(
		&r,
		dir,
		"asset.wav",
		(frames + 1) * size_of([2]f32),
		&stamp,
	)
	testing.expect_value(t, issue, "")
	testing.expect_value(t, got.frames, frames)
}
