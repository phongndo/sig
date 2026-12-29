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
import "core:testing"

@(private = "file")
template_project :: proc(t: ^testing.T, src: string) -> bool {
	if !testing.expect_value(t, store.create(src, "Original"), "") {return false}
	s, err := store.load(src)
	if !testing.expect_value(t, err, "") {return false}
	wav := audio.fixture()
	for id in ([3]string{"keys", "ir", "orphan"}) {
		testing.expect_value(t, files.publish(fmt.aprintf("%s/assets/%s.wav", src, id), wav), "")
	}
	commands := []session.Command {
		session.Tempo{123456},
		session.Import{"keys", "Keys"},
		session.Import{"ir", "Impulse"},
		session.Sample_Loop{"keys", 8, 100},
		session.Track_Create{"synth", "Soft synth"},
		session.Track_Create{"bus", "Music"},
		session.Track_Create{"verb", "Reverb"},
		session.Track_Create{"pad", "Pad"},
		session.Mixer_Set{"synth", -4.5, 0.25},
		session.Mixer_Mute{"pad", true},
		session.Mixer_Solo{"synth", true},
		session.Mixer_Output_Gain{"synth", -3},
		session.Mixer_Route{"synth", "bus"},
		session.Mixer_Send{"synth", "verb", -8},
		session.Effect_Insert{"fx", "verb", "convolver", "ir"},
		session.Effect_Insert{"comp", "bus", "compressor", ""},
		session.Parameter_Set{"comp", "ratio", 3.25},
		session.Effect_Insert{"limit", "", "limiter", ""},
		session.Pattern_Create{"p", "Verse", 4},
		session.Note_Insert{"p", "n", "keys", 300, 72, 97, 480},
		session.Clip_Insert{"a", "synth", "p", 200, nil},
		session.Clip_Insert{"b", "synth", "p", 5 * model.BAR, true},
	}
	if !testing.expect_value(
		t,
		session.apply(s, {origin = "cli", commands = commands}),
		"",
	) {return false}
	return testing.expect_value(t, store.save(src, s), "")
}

@(test)
template_round_trip :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	tmp, err := os.mkdir_temp("", "sig-template-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)
	config := fmt.aprintf("%s/user/config", tmp)
	src := fmt.aprintf("%s/Original.sigproj", tmp)
	if !template_project(t, src) {return}
	names, why := api.template_list(config)
	testing.expect(t, why == "" && len(names) == 0 && !os.exists(config))
	testing.expect(
		t,
		api.template_save(config, src, "Full song", true, 2) != "" && !os.exists(config),
	)
	if !testing.expect_value(t, api.template_save(config, src, "Full song"), "") {return}
	testing.expect_value(t, api.template_save(config, src, "Blank rack", false, 1), "")
	testing.expect(t, api.template_save(config, src, "Full song", false) != "")
	names, why = api.template_list(config)
	testing.expect(
		t,
		why == "" && len(names) == 2 && names[0] == "Blank rack" && names[1] == "Full song",
	)
	info := api.template_info(config, "Full song")
	testing.expect(
		t,
		info.error == "" &&
		info.clips == 2 &&
		info.notes == 1 &&
		info.samples == 2 &&
		info.effects == 3 &&
		info.routes == 2,
	)
	s, read_err := store.load(src)
	if !testing.expect(t, read_err == "" && s.revision == 1 && len(s.undo) == 1) {return}
	testing.expect(t, os.remove_all(src) == nil)
	for name, i in names {
		dst := fmt.aprintf("%s/Take %d.sigproj", tmp, i)
		if !testing.expect_value(t, api.template_new(config, name, dst), "") {return}
		testing.expect(t, api.template_new(config, name, dst) != "")
		created, problem := store.load(dst)
		if !testing.expect_value(t, problem, "") {return}
		testing.expect(
			t,
			created.revision == 0 &&
			len(created.undo) == 0 &&
			len(created.redo) == 0 &&
			created.request_id == "",
		)
		p := &created.project
		testing.expect_value(t, p.name, fmt.aprintf("Take %d", i))
		testing.expect_value(t, p.tempo_milli, s.project.tempo_milli)
		testing.expect(
			t,
			len(p.tracks) == 4 && len(p.samples) == 2 && len(p.routes) == 2 && len(p.effects) == 3,
		)
		for tr, j in p.tracks {testing.expect_value(t, tr, s.project.tracks[j])}
		for sample, j in p.samples {testing.expect_value(t, sample, s.project.samples[j])}
		for route, j in p.routes {testing.expect_value(t, route, s.project.routes[j])}
		before, _ := json.marshal(
			s.project.effects,
		); after, _ := json.marshal(p.effects); testing.expect_value(t, string(after), string(before))
		testing.expect(t, !os.exists(fmt.aprintf("%s/assets/orphan.wav", dst)))
		if name == "Full song" {
			if !testing.expect(
				t,
				len(p.patterns) == 1 && len(p.patterns[0].notes) == 1 && len(p.clips) == 2,
			) {return}
			testing.expect_value(t, p.patterns[0].notes[0], s.project.patterns[0].notes[0])
			for clip, j in p.clips {testing.expect_value(t, clip, s.project.clips[j])}
		} else {
			if !testing.expect(t, len(p.patterns) == 2 && len(p.clips) == 2) {return}
			testing.expect(t, p.clips[0].track == "synth" && p.clips[1].track == "pad")
			for pattern in p.patterns {testing.expect(t, len(pattern.notes) == 0 && pattern.length == 2 * model.BAR)}
		}
	}
}

@(test)
template_isolation_and_rollback :: proc(t: ^testing.T) {
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)
	tmp, err := os.mkdir_temp("", "sig-template-bad-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(tmp)
	config := fmt.aprintf("%s/config", tmp)
	src := fmt.aprintf("%s/Source.sigproj", tmp)
	dst := fmt.aprintf("%s/Dest.sigproj", tmp)
	if !template_project(t, src) {return}
	for bad in ([]string{"", "..", "../foo", "a/b", `a\b`, " leading", "trailing ", "hidden.", "a\nb"}) {
		testing.expect(
			t,
			api.template_save(config, src, bad) != "" && api.template_new(config, bad, dst) != "",
		)
	}
	testing.expect(t, !os.exists(config) && !os.exists(dst))
	testing.expect_value(t, api.template_save(config, src, "Good"), "")
	catalog := fmt.aprintf("%s/templates", config)
	good := fmt.aprintf("%s/Good.sigtemplate", catalog)
	bad := fmt.aprintf("%s/Bad.sigtemplate", catalog)
	ir := fmt.aprintf("%s/assets/ir.wav", src)
	testing.expect(t, os.write_entire_file(ir, "corrupt") == nil)
	testing.expect(t, api.template_save(config, src, "Bad") != "" && !os.exists(bad))
	testing.expect_value(t, api.template_new(config, "Good", dst), "")
	testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s/assets/ir.wav", dst), "broken copy") == nil,
	)
	testing.expect(t, os.remove_all(dst) == nil)
	testing.expect_value(t, api.template_new(config, "Good", dst), "")
	testing.expect(t, os.remove_all(dst) == nil)
	when ODIN_OS != .Windows {
		testing.expect(t, os.symlink(good, bad) == nil)
		testing.expect(t, api.template_new(config, "Bad", dst) != "" && !os.exists(dst))
		names, why := api.template_list(config)
		testing.expect(t, why == "" && len(names) == 1 && names[0] == "Good")
		alias := fmt.aprintf("%s/alias", tmp)
		testing.expect(t, os.symlink(config, alias) == nil)
		testing.expect(t, api.template_new(alias, "Good", dst) != "" && !os.exists(dst))
		testing.expect(
			t,
			os.remove(ir) == nil && os.symlink(fmt.aprintf("%s/assets/ir.wav", good), ir) == nil,
		)
		testing.expect(
			t,
			api.template_save(config, src, "Link") != "" &&
			!os.exists(fmt.aprintf("%s/Link.sigtemplate", catalog)),
		)
	}
	testing.expect(t, os.remove(fmt.aprintf("%s/assets/ir.wav", good)) == nil)
	testing.expect(t, api.template_new(config, "Good", dst) != "" && !os.exists(dst))
}
