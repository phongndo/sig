package core_tests

import "../../src/model"
import "../../src/session"
import "../../src/store"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

@(private = "file")
preset :: proc(id: string, asset: int) -> model.Plugin_Preset {
	return {id, "Lead", "", "clap", "dev.Sig.Tone", fmt.aprintf("%064x", asset), 128}
}

@(test)
preset_identity_edit_and_history :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	s := session.create("Sounds")
	a, b := preset("a", 1), preset("b", 2)
	add := session.Batch {
		commands          = []session.Command {
			session.Track_Create{"bass", "Bass"},
			session.Preset_Import{b, false},
			session.Preset_Import{a, false},
			session.Preset_Assign{"a", "bass"},
			session.Preset_Assign{"b", "bass"},
			session.Track_Rename{"bass", "Synth"},
		},
		expected_revision = 0,
	}
	if !testing.expect_value(t, session.apply(&s, add), "") {return}
	initial := s.project.plugin_presets
	if !testing.expect_value(t, len(initial), 2) {return}
	testing.expect(t, initial[0].id == "b" && initial[1].id == "a")
	testing.expect(t, initial[0].track == "bass" && initial[1].track == "bass")

	invalid := []session.Command {
		session.Preset_Import{a, false},
		session.Preset_Import{preset("x", 3), true},
		session.Preset_Assign{"a", "unknown"},
		session.Preset_Assign{"x", ""},
		session.Preset_Rename{"x", "Keys"},
		session.Preset_Rename{"a", ""},
		session.Preset_Remove{"x"},
	}
	for bad in invalid {
		ops := []session.Command{session.Preset_Rename{"b", "Draft"}, bad}
		testing.expect(t, session.apply(&s, {commands = ops}) != "")
		testing.expect(t, s.revision == 1 && s.project.plugin_presets[0].name == "Lead")
	}
	replace := session.Batch {
		commands          = []session.Command {
			session.Preset_Import{preset("b", 3), true},
			session.Preset_Rename{"b", "New"},
			session.Track_Remove{"bass"},
		},
		expected_revision = 0,
	}
	testing.expect(t, session.apply(&s, replace) != "")
	replace.expected_revision, replace.dry_run = 1, true
	testing.expect_value(t, session.apply(&s, replace), "")
	testing.expect_value(t, s.revision, 1)
	replace.dry_run = false
	if !testing.expect_value(t, session.apply(&s, replace), "") {return}
	after := s.project.plugin_presets
	testing.expect(t, after[0].id == "b" && after[0].name == "New" && after[0].sha256 != b.sha256)
	testing.expect(t, after[0].track == "" && after[1].track == "")
	testing.expect(t, initial[0].sha256 == b.sha256 && initial[1].track == "bass")
	testing.expect_value(t, session.travel(&s, false, 2, "test"), "")
	testing.expect_value(t, s.project.plugin_presets[0], initial[0])
	testing.expect_value(t, session.travel(&s, true, 3, "test"), "")
	testing.expect_value(t, s.project.plugin_presets[0], after[0])
	remove := []session.Command{session.Preset_Remove{"b"}}
	testing.expect_value(t, session.apply(&s, {commands = remove}), "")
	testing.expect(t, len(s.project.plugin_presets) == 1 && s.project.plugin_presets[0] == a)
}

@(test)
preset_validation_and_shared_asset_budget :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	s := session.create("Sounds")
	a := preset("a", 1)
	a.class_id = fmt.aprintf("%sA", strings.repeat("音", 341))
	a.bytes = model.MAX_PRESET_BYTES
	b := preset("b", 2)
	b.format, b.class_id = "vst3", "BA43010274724D0EA6ED32719D412F71"
	b.bytes = 32 + len(b.class_id)
	s.project.plugin_presets = []model.Plugin_Preset{a, b}
	testing.expect_value(t, session.validate(&s), "")
	for id in ([]string{"", "a\n", "a\x00", "\x7f", "\u0085", "\xff", fmt.aprintf("%sx", a.class_id)}) {
		testing.expect(t, !model.valid_plugin_class("clap", id))
	}
	for id in ([]string{"", b.class_id[:31], strings.to_lower(b.class_id), strings.repeat("G", 32)}) {
		testing.expect(t, !model.valid_plugin_class("vst3", id))
	}
	testing.expect(t, !model.valid_plugin_class("au", b.class_id))
	for hash in ([]string{"", a.sha256[:63], strings.repeat("A", 64), strings.repeat("/", 64)}) {
		testing.expect(t, !model.valid_preset_sha256(hash))
	}
	invalid := [10]model.Plugin_Preset{}
	for &bad in invalid {bad = b}
	invalid[0].id = a.id
	invalid[1].id = "../b"
	invalid[2].class_id = "short"
	invalid[3].bytes -= 1
	invalid[4].bytes = model.MAX_PRESET_BYTES + 1
	invalid[5].sha256 = ""
	invalid[6].name = "bad\n"
	// Sharing a digest requires matching format, class and byte count.
	invalid[7].sha256 = a.sha256
	invalid[8], invalid[9] = a, a
	invalid[8].id, invalid[9].id = "b", "b"
	invalid[8].bytes -= 1
	invalid[9].class_id = "dev.Other"
	for bad, i in invalid {
		s.project.plugin_presets[1] = bad
		testing.expectf(t, session.validate(&s) != "", "accepted invalid preset %d", i)
	}
	rows := make([]model.Plugin_Preset, model.MAX_PLUGIN_PRESETS + 1)
	for &p, i in rows {
		p = preset(fmt.aprintf("p%d", i), i % 16)
		p.bytes = 8 << 20
	}
	s.project.plugin_presets = rows[:model.MAX_PLUGIN_PRESETS]
	testing.expect_value(t, session.validate(&s), "")
	s.project.plugin_presets = rows
	testing.expect(t, session.validate(&s) != "")
	// Exactly 128 MiB across sixteen distinct assets. A single byte more fails.
	s.project.plugin_presets = rows[:16]
	rows[15].bytes += 1
	testing.expect(t, session.validate(&s) != "")
	rows[15].bytes -= 1
	testing.expect_value(t, session.validate(&s), "")
}

@(test)
preset_manifest_migration_and_limits :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	root, err := os.mkdir_temp("", "sig-presets-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	path := fmt.aprintf("%s/project.json", root)
	s := session.create("Sounds")
	s.revision = 2
	s.undo = []session.Snapshot{{project = s.project}}
	s.redo = []session.Snapshot{{project = s.project}}
	fresh, ok := store.encode(store.compress(&s))
	if !testing.expect(t, ok && store.manifest(fresh)) {return}
	mixed, _ := strings.replace(string(fresh), `,"plugin_presets":[]`, "", 1)
	testing.expect(t, !store.manifest(transmute([]byte)mixed))
	legacy, _ := strings.replace_all(
		string(pre_freeze_fixture(fresh)),
		`"schema":14`,
		`"schema":11`,
	)
	testing.expect(t, !store.manifest(transmute([]byte)legacy))
	legacy, _ = strings.replace_all(legacy, `,"plugin_presets":[]`, "")
	if !testing.expect(t, os.write_entire_file(path, legacy) == nil) {return}
	loaded, why := store.load(root)
	if !testing.expect_value(t, why, "") {return}
	testing.expect(t, loaded.schema == session.SCHEMA && len(loaded.project.plugin_presets) == 0)
	for stack in ([2][]session.Snapshot{loaded.undo, loaded.redo}) {
		testing.expect(t, len(stack) == 1 && len(stack[0].project.plugin_presets) == 0)
	}
	a := preset("a", 1)
	a.class_id = strings.repeat(`"\`, 512)
	a.bytes = 32 + len(a.class_id)
	loaded.redo[0].project.plugin_presets = []model.Plugin_Preset{a}
	if !testing.expect_value(t, store.save(root, loaded), "") {return}
	reopened, problem := store.load(root)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect_value(t, reopened.redo[0].project.plugin_presets[0], a)
	disk := store.compress(reopened)
	data, wrote := store.encode(disk)
	if !testing.expect(t, wrote && store.manifest(data)) {return}
	malformed := [][2]string {
		{`"bytes":1056`, `"bytes":"1056"`},
		{`"bytes":1056`, `"bytes":1056.0`},
		{`"class_id":`, `"class_id":"x","class_id":`},
		{`"format":"clap",`, ""},
		{`"track":""`, `"track":"","path":"/unsafe"`},
	}
	for pair in malformed {
		bad, changed := strings.replace(string(data), pair[0], pair[1], 1)
		testing.expectf(t, changed && !store.manifest(transmute([]byte)bad), "allowed %s", pair[1])
	}
	// The shape is valid but metadata in the redo snapshot is not.
	bad_digest, changed := strings.replace(string(data), a.sha256, strings.repeat("A", 64), 1)
	if !testing.expect(t, changed && os.write_entire_file(path, bad_digest) == nil) {return}
	_, rejected := store.load(root)
	testing.expect(t, rejected != "")
	disk.redo[0].project.plugin_presets = make([]model.Plugin_Preset, model.MAX_PLUGIN_PRESETS + 1)
	raw, err_json := json.marshal(disk, {})
	testing.expect(t, err_json == nil && !store.manifest(raw))
	_, expanded := store.expand(&disk)
	testing.expect(t, expanded != "")
	_, encoded := store.encode(disk)
	testing.expect(t, !encoded)
}

@(test)
midi_preset_references :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	s := session.create("Sounds")
	s.project.samples = []model.Sample {
		{id = "a", name = "Score", kind = model.SOUND_MIDI},
		{id = "b", name = "Double", kind = model.SOUND_MIDI},
		{id = "c", name = "Keys", kind = model.SOUND_KEYS},
		{id = "d", name = "Wave"},
	}
	a := preset("lead", 1)
	s.project.plugin_presets = []model.Plugin_Preset{a}
	testing.expect(t, !model.preset_in_use(&s.project, ""))
	bind := []session.Command{session.Sound_Preset{"a", "lead"}, session.Sound_Preset{"b", "lead"}}
	if !testing.expect_value(t, session.apply(&s, {commands = bind}), "") {return}
	testing.expect(
		t,
		model.preset_in_use(&s.project, "lead") && s.undo[0].project.samples[0].preset == "",
	)
	other := preset("lead", 2)
	other.class_id = "dev.Sig.Other"
	invalid := []session.Command {
		session.Sound_Preset{"x", "lead"},
		session.Sound_Preset{"a", "unknown"},
		session.Sound_Preset{"c", "lead"},
		session.Sound_Preset{"d", "lead"},
		session.Sound_Preset{"c", ""},
		session.Preset_Remove{"lead"},
		session.Preset_Import{other, true},
	}
	for bad in invalid {
		partial := []session.Command{session.Sound_Preset{"a", ""}, bad}
		testing.expect(t, session.apply(&s, {commands = partial}) != "")
		testing.expect(
			t,
			s.revision == 1 &&
			s.project.samples[0].preset == "lead" &&
			s.project.plugin_presets[0] == a,
		)
	}
	replace := []session.Command{session.Preset_Import{preset("lead", 3), true}}
	testing.expect_value(t, session.apply(&s, {commands = replace}), "")
	testing.expect_value(t, s.project.plugin_presets[0], preset("lead", 3))
	testing.expect_value(t, session.travel(&s, false, 2, "test"), "")
	testing.expect_value(t, s.project.plugin_presets[0], a)
	drop := []session.Command {
		session.Sound_Preset{"a", ""},
		session.Sound_Preset{"b", ""},
		session.Preset_Remove{"lead"},
	}
	testing.expect_value(t, session.apply(&s, {commands = drop}), "")
	testing.expect(
		t,
		!model.preset_in_use(&s.project, "lead") && len(s.project.plugin_presets) == 0,
	)
	testing.expect_value(t, session.travel(&s, false, 4, "test"), "")
	testing.expect(t, model.preset_in_use(&s.project, "lead") && s.project.plugin_presets[0] == a)
	testing.expect_value(t, session.travel(&s, true, 5, "test"), "")
	testing.expect(t, !model.preset_in_use(&s.project, "lead"))
}

@(test)
midi_preset_history_migration :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	root, err := os.mkdir_temp("", "sig-assignment-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	path := fmt.aprintf("%s/project.json", root)
	s := session.create("Sounds")
	s.project.samples = []model.Sample{{id = "a", name = "Score", kind = model.SOUND_MIDI}}
	s.project.plugin_presets = []model.Plugin_Preset{preset("lead", 1)}
	s.revision = 2
	s.undo = []session.Snapshot{{project = s.project}}
	s.redo = []session.Snapshot{{project = s.project}}
	disk := store.compress(&s)
	disk.schema = 13
	data, ok := store.encode(disk)
	if !testing.expect(
		t,
		ok &&
		!strings.contains(string(data), `"preset"`) &&
		os.write_entire_file(path, pre_freeze_fixture(data)) == nil,
	) {return}
	loaded, why := store.load(root)
	if !testing.expect_value(t, why, "") {return}
	for p in ([3]model.Project{loaded.project, loaded.undo[0].project, loaded.redo[0].project}) {
		testing.expect_value(t, p.samples[0].preset, "")
	}
	// Only redo requires schema 14. Each link must resolve in its own
	// snapshot even when the state asset itself is unavailable.
	loaded.redo[0].project.samples[0].preset = "lead"
	if !testing.expect_value(t, store.save(root, loaded), "") {return}
	reopened, problem := store.load(root)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect_value(t, reopened.redo[0].project.samples[0].preset, "lead")
	fresh, read_err := os.read_entire_file(path, context.allocator)
	if !testing.expect(t, read_err == nil) {return}
	fresh = pre_freeze_fixture(fresh)
	if !testing.expect(t, store.manifest(fresh)) {return}
	invalid := [][2]string {
		{`"schema":14`, `"schema":13`},
		{`"preset":"lead"`, `"preset":"gone"`},
		{`"preset":"lead"`, `"preset":null`},
		{`"preset":"lead"`, `"preset":"lead","preset":"lead"`},
		{`"kind":"midi","preset"`, `"preset"`},
		{`"kind":"midi","preset"`, `"kind":"keys-v1","preset"`},
	}
	for replacement in invalid {
		bad, changed := strings.replace(string(fresh), replacement[0], replacement[1], 1)
		if !testing.expect(t, changed && os.write_entire_file(path, bad) == nil) {return}
		_, why_bad := store.load(root)
		testing.expectf(t, why_bad != "", "accepted %s", replacement[1])
	}
}
