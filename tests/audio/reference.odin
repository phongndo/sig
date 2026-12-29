package audio_tests

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:testing"

@(private = "file")
reference_impulses :: proc(rate, frames: int) -> []byte {
	raw := make([]byte, 44 + frames * 4)
	header := audio.header(rate, 2, frames)
	copy(raw, header[:])
	raw[45] = 0x80 // first left sample = -1
	raw[len(raw) - 3] = 0x20 // last left sample = 0.25
	if frames > rate * 8 {raw[47 + rate * 8 * 4] = 0x40}
	return raw
}

@(private = "file")
reference_dir :: proc(t: ^testing.T, raw: []byte) -> string {
	dir, err := os.mkdir_temp("", "sig-reference-*", context.allocator)
	if !testing.expect(t, err == nil) {return ""}
	testing.expect(t, os.mkdir(fmt.aprintf("%s/assets", dir)) == nil)
	testing.expect(t, os.write_entire_file(fmt.aprintf("%s/assets/take.wav", dir), raw) == nil)
	return dir
}

@(test)
reference_reader_limits_and_replacement :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	raw := reference_impulses(48000, 2)
	root := reference_dir(t, raw)
	if root == "" {return}
	defer os.remove_all(root)
	dir := files.subdir(root, "assets")
	if !testing.expect(t, dir != files.INVALID) {return}
	defer files.close(dir)
	leaf :: "take.wav"
	_, denied := files.open_leaf_reader(dir, "../take.wav", len(raw))
	testing.expect(t, denied != "")
	_, too_big := files.open_leaf_reader(dir, leaf, len(raw) - 1)
	testing.expect(t, too_big != "")
	r, err := files.open_leaf_reader(dir, leaf, len(raw))
	if !testing.expect_value(t, err, "") {return}
	defer files.close_reader(&r)
	out: [4]byte
	testing.expect(t, !files.read_exact(&r, -1, out[:]))
	testing.expect(t, !files.read_exact(&r, len(raw) - 3, out[:]))
	testing.expect(t, !files.read_exact(&r, max(int), out[:]))
	testing.expect(t, files.read_exact(&r, len(raw), nil))
	// A replacement at the same name must never redirect an already pinned read.
	if !testing.expect_value(
		t,
		files.publish_leaf(dir, leaf, []byte{1, 2, 3, 4}, true),
		"",
	) {return}
	testing.expect(t, files.read_exact(&r, 0, out[:]) && string(out[:]) == "RIFF")
	testing.expect(t, files.read_exact(&r, 44, out[:]) && string(out[:]) == string(raw[44:48]))
	_, copy_err := audio.copy_project_wave(&r, dir, "copy.wav", len(raw))
	testing.expect_value(t, copy_err, "")
	files.close_reader(&r)
	testing.expect(t, !files.read_exact(&r, 0, out[:]))
}

@(test)
reference_waveform_and_transport :: proc(t: ^testing.T) {
	work, keep: vm.Arena
	defer vm.arena_destroy(&work)
	defer vm.arena_destroy(&keep)
	context.allocator = vm.arena_allocator(&work)
	// Eight bars at 120 BPM plus a sub-tick tail. Impulses mark the
	// beginning, midpoint and final frame, including polarity and channel.
	SOURCE :: 44100
	FRAMES :: 16 * SOURCE + 13
	raw := reference_impulses(SOURCE, FRAMES)
	root := reference_dir(t, raw)
	if root == "" {return}
	want, werr := audio.waveform_bytes(raw)
	if !testing.expect_value(t, werr, "") {os.remove_all(root); return}
	id_bytes := []byte{'t', 'a', 'k', 'e'}
	id := string(id_bytes)
	p := model.Project {
		name        = "Session",
		tempo_milli = 120_000,
		tracks      = []model.Track{{id = "main", name = "Main"}},
		samples     = []model.Sample{{id = id, name = "Take"}},
		patterns    = []model.Pattern {
			{
				id = "p",
				name = "P",
				length = 8 * model.BAR,
				notes = []model.Note{{id = "n", sample = id, key = 60, velocity = 127}},
			},
		},
		clips       = []model.Clip{{id = "c", pattern = "p", track = "main"}},
	}
	context.allocator = vm.arena_allocator(&keep)
	plan, why := audio.compile(&p, root, SOURCE)
	other, why2 := audio.compile(&p, root, 48000)
	p.patterns[0].length = model.BAR
	bar, why3 := audio.compile(&p, root, SOURCE)
	p.patterns[0].length = 8 * model.BAR + 1
	extended, why4 := audio.compile(&p, root, SOURCE)
	os.remove_all(root)
	if !testing.expect(t, why == "" && why2 == "" && why3 == "" && why4 == "") {return}
	// Invalidate the original sample ID and release all project state.
	id_bytes[0] = 'x'
	vm.arena_free_all(&work)
	testing.expect(t, audio.full_recording(plan) && audio.full_recording(other))
	testing.expect(
		t,
		!audio.full_recording(nil) &&
		!audio.full_recording(bar) &&
		!audio.full_recording(extended),
	)
	testing.expect(
		t,
		plan.length == 16 * SOURCE && plan.frames == FRAMES && bar.length == 2 * SOURCE,
	)
	w: audio.Waveform
	ok: bool
	middle: [3][2]f32
	tail, looped: [2][2]f32
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		w, ok = audio.plan_waveform(other, "take")
		cursor: audio.Cursor
		levels: audio.Levels
		audio.seek(other, &cursor, 8 * 48000 - 1)
		audio.process_metered(other, &cursor, middle[:], false, &levels)
		audio.seek(plan, &cursor, FRAMES - 1)
		audio.process(plan, &cursor, tail[:], false)
		audio.seek(plan, &cursor, plan.length - 1)
		audio.process(plan, &cursor, looped[:], true)
	}
	testing.expect(t, ok && w == want)
	testing.expect(t, middle[1].x == 0 && abs(middle[1].y - 0.5) < 0.0001)
	// At 44.1 -> 48 kHz each adjacent output lies 0.91875 source
	// frames away. The linear interpolator preserves the impulse phase.
	testing.expect(t, abs(middle[0].y - 0.040625) < 0.0001 && abs(middle[2].y - 0.040625) < 0.0001)
	testing.expect(t, tail[0].x == 0.25 && tail[1].x == 0)
	testing.expect(t, looped[0].x == 0 && looped[1].x == -1)
	_, missing := audio.plan_sample(other, "absent")
	testing.expect(t, !missing)
}
