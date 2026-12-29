#+feature dynamic-literals
package core_tests

import "../../src/api"
import "../../src/audio"
import "../../src/files"
import "../../src/model"
import "../../src/session"
import "../../src/store"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

@(test)
freeze_clip :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	tmp, err := os.mkdir_temp("", "sig-freeze-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)
	root := fmt.aprintf("%s/Take.sigproj", tmp)
	testing.expect_value(t, store.create(root, "Take"), "")
	s := session.create("Take")
	ops := []session.Command {
		session.Track_Create{"keys", "Keys"},
		session.Pattern_Create{"p", "Source", 1},
		session.Pattern_Resize{"p", 971},
		session.Tempo{109300},
		session.Meter{7, 8},
		session.Import{"tone", "Tone"},
		session.Import{"noise", "Noise"},
		session.Note_Insert{"p", "first", "tone", 13, 71, 105, 301},
		session.Note_Insert{"p", "freeze", "noise", 251, 66, 123, nil},
		session.Note_Insert{"p", "last", "tone", 968, 48, 55, nil},
		session.Clip_Insert{"a", "keys", "p", 937, true},
		session.Clip_Insert{"b", "keys", "p", 4001, nil},
	}
	testing.expect_value(t, session.apply(&s, {commands = ops, origin = "seed"}), "")
	testing.expect_value(t, store.save(root, &s), "")
	part, why := model.clip_score(&s.project, 1, "a", "tone", false)
	if !testing.expect(t, why == "" && len(part.notes) == 2) {return}
	testing.expect_value(t, part.version, 2)
	testing.expect_value(t, part.meter, model.Meter{7, 8})
	testing.expect_value(t, part.start_tick, 937)
	testing.expect_value(t, part.notes[0], model.Score_Note{13, 301, 71, 105})
	testing.expect_value(t, part.notes[1], model.Score_Note{968, 3, 48, 55})
	frames := model.frame(937 + 971, 109300, 48000) - model.frame(937, 109300, 48000)
	path := fmt.aprintf("%s/Instrument.wav", tmp)
	asset := fmt.aprintf("%s/assets/take.wav", root)
	short := fmt.aprintf("%s/short.wav", tmp)
	for n in ([2]int{frames - 1, frames + 11}) {
		pcm := make([]byte, 44 + n * 4)
		h := audio.header(48000, 2, n)
		copy(pcm, h[:])
		testing.expect_value(t, files.publish(short if n < frames else path, pcm), "")
	}
	args := json.Object {
		"id"     = "take",
		"clip"   = "a",
		"sample" = "tone",
		"path"   = path,
	}
	_, ok := api.call_object(root, "clip_freeze", args, "cli", {})
	testing.expect(t, !ok)
	args["expected_revision"] = i64(0)
	_, ok = api.call_object(root, "clip_freeze", args, "cli", {})
	testing.expect(t, !ok)
	args["expected_revision"] = i64(1)
	_, ok = api.call_object(root, "clip_freeze", args, "mcp", {})
	testing.expect(t, !ok)
	_, ok = api.call_object(
		root,
		"clip_score",
		json.Object{"clip" = "a", "sample" = "tone", "output" = asset},
		"mcp",
		{},
	)
	testing.expect(t, !ok)
	for bad in ([]json.Object{{"whole_pattern" = true}, {"dry_run" = true}, {"id" = "p"}, {"clip" = "missing"}, {"path" = short}, {"sample" = "missing"}}) {
		for k, v in bad {
			prior, exists := args[k]
			args[k] = v
			_, ok = api.call_object(root, "clip_freeze", args, "cli", {})
			testing.expect(t, !ok)
			if exists {args[k] = prior} else {delete_key(&args, k)}
		}
	}
	stale: api.Validated
	_, _ = api.head(root, &stale)
	stale.manifest[0] = '!'
	_, ok = api.call_object(root, "clip_freeze", args, "desktop", {}, nil, &stale)
	testing.expect(t, !ok && !os.exists(asset))
	before, _ := api.head(root)
	testing.expect(
		t,
		before.revision == 1 && before.origin == "seed" && len(before.project.samples) == 2,
	)
	reply, success := api.call_object(root, "clip_freeze", args, "desktop", {})
	if !testing.expect(t, success, string(reply)) {return}
	after, _ := api.head(root)
	p := after.project
	testing.expect(
		t,
		after.revision == 2 &&
		after.origin == "desktop" &&
		after.undo_depth == before.undo_depth + 1,
	)
	testing.expect_value(t, p.clips[0], model.Clip{"a", "keys", "take", 937, true})
	testing.expect_value(t, p.clips[1], s.project.clips[1])
	testing.expect_value(t, len(p.patterns[0].notes), 3)
	frozen := p.patterns[1]
	if !testing.expect(t, frozen.length == 971 && len(frozen.notes) == 2) {return}
	testing.expect_value(t, frozen.notes[0], s.project.patterns[0].notes[1])
	testing.expect_value(t, frozen.notes[1], model.Note{"first", "take", 0, 60, 127, 0, ""})
	testing.expect(t, os.exists(asset) && p.samples[2].name == "Instrument.wav")
	_, ok = api.call_object(root, "undo", json.Object{}, "desktop", {})
	testing.expect(t, ok && os.exists(asset))
	undone, _ := api.head(root)
	testing.expect(
		t,
		undone.project.clips[0] == s.project.clips[0] &&
		len(undone.project.samples) == 2 &&
		len(undone.project.patterns) == 1,
	)
	delete_key(&args, "sample")
	args["whole_pattern"] = true
	args["expected_revision"] = i64(3)
	reply, success = api.call_object(root, "clip_freeze", args, "cli", {})
	if !testing.expect(t, success, string(reply)) {return}
	whole, _ := api.head(root)
	p = whole.project
	testing.expect(t, whole.revision == 4 && whole.redo_depth == 0 && p.patterns[1].length == 971)
	testing.expect(t, len(p.patterns[1].notes) == 1 && p.patterns[1].notes[0].sample == "take")
}

@(test)
freeze_dense_lane :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	tmp, err := os.mkdir_temp("", "sig-dense-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)

	s := session.create("Dense")
	p := &s.project
	p.tempo_milli = 400000
	p.tracks = {{id = "keys", name = "Keys"}}
	p.samples = {{id = "lead", name = "Lead"}, {id = "pad", name = "Pad"}}
	p.clips = {{"a", "keys", "p", 0, false}, {"b", "keys", "p", 40000, false}}
	notes := make([]model.Note, model.MAX_NOTES)
	for &n, i in notes {n = {fmt.aprintf("n%d", i), "lead", i, 60, 64, 1, ""}}
	// Leave two other notes in source order, including the usual trigger ID.
	notes[0] = {"freeze", "pad", 17, 54, 76, 19, ""}
	notes[4098] = {"pad", "pad", 0, 57, 79, 0, ""}
	p.patterns = {{"p", "Part", model.MAX_NOTES, notes, nil}}
	data, why := api.score_bytes(p, 0, "a", "", true)
	if !testing.expect(
		t,
		why == "" && len(data) > 65536 && len(data) <= model.MAX_SCORE_BYTES,
		why,
	) {
		return
	}
	path := fmt.aprintf("%s/Dense.wav", tmp)
	frames := model.frame(model.MAX_NOTES, p.tempo_milli, 8000)
	pcm := make([]byte, 44 + frames * 4)
	h := audio.header(8000, 2, frames)
	copy(pcm, h[:])
	testing.expect_value(t, files.publish(path, pcm), "")
	args := json.Object {
		"id"                = "take",
		"clip"              = "a",
		"sample"            = "lead",
		"path"              = path,
		"expected_revision" = i64(0),
	}
	// The replacement needs exactly three additional project notes.
	for room in ([2]int{0, 3}) {
		scratch: vm.Arena
		defer vm.arena_destroy(&scratch)
		context.allocator = vm.arena_allocator(&scratch)
		root := fmt.aprintf("%s/Dense%d.sigproj", tmp, room)
		testing.expect_value(t, store.create(root, "Dense"), "")
		p.patterns[0].notes = notes[:model.MAX_NOTES - room]
		if !testing.expect_value(t, store.save(root, &s), "") {return}
		reply, ok := api.call_object(root, "clip_freeze", args, "cli", {})
		if room == 0 {
			testing.expect(
				t,
				!ok && strings.contains(string(reply), "freeze would exceed 32768 project notes"),
			)
			testing.expect(t, !os.exists(fmt.aprintf("%s/assets/take.wav", root)))
			unchanged, read_err := api.head(root)
			testing.expect(t, read_err == "" && unchanged.revision == 0)
			continue
		}
		if !testing.expect(t, ok, string(reply)) {return}
		head, read_err := api.head(root)
		if !testing.expect(
			t,
			read_err == "" && head.revision == 1 && head.undo_depth == 1,
			read_err,
		) {return}
		q := head.project
		testing.expect_value(t, q.clips[0].pattern, "take")
		testing.expect_value(t, q.clips[1], p.clips[1])
		testing.expect_value(t, len(q.patterns[0].notes), model.MAX_NOTES - room)
		frozen := q.patterns[1].notes
		if !testing.expect_value(t, len(frozen), 3) {return}
		testing.expect_value(t, frozen[0], notes[0])
		testing.expect_value(t, frozen[1], notes[4098])
		testing.expect_value(t, frozen[2], model.Note{"n1", "take", 0, 60, 127, 0, ""})
	}
}
