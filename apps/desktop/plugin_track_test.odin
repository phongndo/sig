package main

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import "core:fmt"
import "core:os"
import "core:strings"
import "core:testing"
import s "vendor:sdl3"

@(test)
plugin_track_validation :: proc(t: ^testing.T) {
	job := Plugin_Job {
		task     = .Print,
		format   = "clap",
		id       = "fx",
		output   = "test.wav",
		track    = "bus",
		revision = 3,
	}
	valid := Plugin_Reply {
		ok              = true,
		format          = "clap",
		id              = "fx",
		output          = "test.wav",
		track           = "bus",
		revision        = 3,
		tap             = "post-fader",
		sample_rate     = RATE,
		input_frames    = RATE,
		latency_frames  = 100,
		tail_frames     = 50,
		rendered_frames = RATE + 50,
	}
	job.reply = valid
	testing.expect_value(t, plugin_validate(&job), "")
	for i in 0 ..< 11 {
		job.reply = valid
		r := &job.reply
		switch i {
		case 0:
			r.track = "other"
		case 1:
			r.tap = "pre-fader"
		case 2:
			r.revision += 1
		case 3:
			r.sample_rate = 44100
		case 4:
			r.input_frames = 0
		case 5:
			r.latency_frames = -1
		case 6:
			r.latency_frames = 10 * RATE + 1
		case 7:
			r.rendered_frames -= 1
		case 8:
			r.tail_capped = true
		case 9:
			r.input_frames = RATE * 600
			r.rendered_frames = r.input_frames + r.tail_frames
		case 10:
			r.tail_frames = RATE * 10 + 1
			r.rendered_frames = r.input_frames + r.tail_frames
		}
		testing.expect(t, plugin_validate(&job) != "", fmt.tprintf("bad track response %d", i))
	}
}

@(test)
plugin_track_stale_project :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-track-print-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e: Editor
	if !init_held_editor(t, &e, dir) {return}
	defer close_editor(&e)
	job := Plugin_Job {
		root     = e.root,
		base     = e.current,
		inode    = e.inode,
		modified = e.modified,
	}
	testing.expect(t, plugin_same_project(&job))
	job.inode += 1
	testing.expect(t, !plugin_same_project(&job))
	// Simulate a different save at the same revision with indistinguishable
	// file stamps. Compare the original, immutable bytes as well.
	raw, _ := strings.replace_all(string(e.current.validated.manifest), "Held", "Bold")
	defer delete(raw)
	if !testing.expect(
		t,
		raw != string(e.current.validated.manifest) &&
		os.write_entire_file(e.manifest, transmute([]byte)raw) == nil,
	) {return}
	info, why := os.lstat(e.manifest, context.temp_allocator)
	if !testing.expect(t, why == nil) {return}
	job.inode, job.modified = info.inode, info.modification_time
	testing.expect(t, !plugin_same_project(&job))
}

@(test)
plugin_track_limits :: proc(t: ^testing.T) {
	p := model.Project {
		tracks = []model.Track{{id = "keys"}, {id = "bus"}},
	}
	plan := audio.Plan {
		length = PLUGIN_SAMPLE_FRAMES,
	}
	plan.source_audible[1] = true
	slot := Snapshot {
		project = &p,
		plan    = &plan,
	}
	e := Editor {
		current = &slot,
	}
	b := &e.plugin
	b.input = .Track
	b.track_count = 2
	b.track = mix_id("bus")
	testing.expect_value(t, plugin_track_problem(&e, .Add), "")
	plan.length += 1
	testing.expect_value(t, plugin_track_problem(&e, .Add), PLUGIN_SAMPLE_LIMIT)
	testing.expect_value(t, plugin_track_problem(&e, .Preview), PLUGIN_SAMPLE_LIMIT)
	testing.expect_value(t, plugin_track_problem(&e, .Print), "")
	plan.length = RATE * 600 + 1
	testing.expect(t, plugin_track_problem(&e, .Print) != "")
	plan.length = RATE
	p.tracks[1].muted = true
	testing.expect(t, plugin_track_problem(&e, .Print) != "")
	b.track = {}
	testing.expect(t, plugin_track_problem(&e, .Print) != "")
	plugin_cycle_track(&e, 1)
	testing.expect_value(t, listen_id(&b.track), "keys")
	testing.expect(t, plugin_track_problem(&e, .Print) != "")
}

// The desktop fixture supplies the real CLI and two local test modules.
// The saved mixer bus has no clip, and no audio device is opened.
@(private)
plugin_test_tracks :: proc(t: ^testing.T, e: ^Editor, c: ^Canvas) -> bool {
	if !edit(
		e,
		`{"op":"track.create","id":"parallel","name":"Drum return"},{"op":"mixer.send","track":"kit","output":"parallel","gain_db":-6},{"op":"mixer.set","track":"parallel","gain_db":-4,"pan":0.25}`,
	) {testing.expect(t, false); return false}
	reveal_panel(e, .Mixer)
	mix_focus(e, model.index(e.current.project.tracks, "parallel"))
	defer {
		plugin_close(e)
		dispatch(e, {op = .Undo})
		e.mix = {}
		reveal_panel(e, .Sequencer)
	}
	b := &e.plugin
	panel := plugin_panel(c)
	for format in ([2]string{"clap", "vst3"}) {
		rev := e.current.revision
		count := len(e.current.project.samples)
		plugin_open(e)
		if !plugin_wait(t, e) {return false}
		plugin_text(e, format)
		plugin_key(e, {key = s.K_P, mod = s.KMOD_CTRL})
		plugin_text(e, fmt.tprintf("Mix bus %s", format))
		plugin_key(e, {key = s.K_RETURN})
		if !testing.expect(t, b.bank.confirm && b.job == nil) {return false}
		plugin_key(e, {key = s.K_RETURN})
		if !plugin_wait(t, e) ||
		   !testing.expect(
				   t,
				   plugin_ready(b) && b.input == .Track && listen_id(&b.track) == "parallel",
			   ) {return false}
		plugin_key(e, {key = s.K_1, mod = s.KMOD_CTRL})
		testing.expect(t, b.input == .Sample)
		plugin_key(e, {key = s.K_5, mod = s.KMOD_GUI})
		testing.expect(t, b.input == .Track)
		plugin_key(e, {key = s.K_LEFT, mod = s.KMOD_ALT})
		testing.expect(t, listen_id(&b.track) != "parallel")
		c.mx, c.my = panel.x + PLUGIN_SPLIT + 106, panel.y + 458
		action := draw(c, e)
		if !testing.expect(t, action == plugin_action(.Track, 1)) {return false}
		plugin_press(c, e, action, false, false)
		testing.expect(t, listen_id(&b.track) == "parallel")
		if !plugin_test_in_mix(t, e, c, format) {return false}
		// Direct printing is an offline action. Neither preview nor an audio
		// device is required, and the saved mix stays at the same revision.
		e.device = false
		c.mx, c.my = panel.x + 650, panel.y + 514
		testing.expect(t, draw(c, e).op == .None)
		plugin_key(e, {key = s.K_RETURN, mod = s.KMOD_CTRL | s.KMOD_SHIFT})
		if !testing.expect(t, b.job != nil && b.job.task == .Print) ||
		   !plugin_wait(t, e) {return false}
		e.device = true
		direct_path := strings.trim_prefix(string(b.status.hint[:b.status.hint_size]), "Printed ")
		direct, issue := files.read(
			fmt.tprintf("%s/%s", e.root, direct_path),
			audio.MAX_FILE_BYTES,
		)
		defer delete(direct)
		if !testing.expect(
			t,
			issue == "" && b.staged == nil && e.current.revision == rev,
		) {return false}
		plugin_key(e, {key = s.K_SPACE})
		if !plugin_wait(t, e) || !testing.expect(t, b.staged != nil) {return false}
		before := b.staged
		testing.expect(
			t,
			before.reply.track == "parallel" &&
			e.rt.preview_pending.plan.frames == before.reply.rendered_frames,
		)
		if path := os.get_env("SIG_PLUGIN_TRACK_SNAPSHOT", context.temp_allocator);
		   path != "" && format == "vst3" {
			c.mx, c.my = 0, 0
			draw(c, e)
			testing.expect(t, screenshot(c, path))
		}
		data, why := files.read(before.output, audio.MAX_FILE_BYTES)
		defer delete(data)
		if !testing.expect(t, why == "" && string(data) == string(direct)) {return false}
		// A missing preview must fail rather than silently rerun the effect.
		// Restoring it should permit a byte-identical print and import.
		held := fmt.tprintf("%s.held", before.output)
		if !testing.expect(t, os.rename(before.output, held) == nil) {return false}
		plugin_key(e, {key = s.K_RETURN, mod = s.KMOD_CTRL | s.KMOD_SHIFT})
		if !plugin_wait(t, e, true) ||
		   !testing.expect(
				   t,
				   b.staged == before && os.rename(held, before.output) == nil,
			   ) {return false}
		c.mx, c.my = panel.x + 760, panel.y + 454
		action = draw(c, e)
		if !testing.expect(t, action == plugin_action(.Print)) {return false}
		plugin_press(c, e, action, false, false)
		if !testing.expect(t, b.job != nil && b.job.task == .Print) ||
		   !plugin_wait(t, e) {return false}
		path := strings.trim_prefix(string(b.status.hint[:b.status.hint_size]), "Printed ")
		printed, err := files.read(fmt.tprintf("%s/%s", e.root, path), audio.MAX_FILE_BYTES)
		defer delete(printed)
		if !testing.expect(
			t,
			err == "" &&
			string(printed) == string(data) &&
			b.staged == before &&
			e.current.revision == rev &&
			strings.has_prefix(path, "renders/"),
		) {return false}
		plugin_key(e, {key = s.K_RETURN, mod = s.KMOD_CTRL})
		if !testing.expect(
			t,
			!b.active &&
			e.current.revision == rev + 1 &&
			len(e.current.project.samples) == count + 1,
		) {return false}
		sample := e.current.project.samples[count]
		added, problem := files.read(
			fmt.tprintf("%s/assets/%s.wav", e.root, sample.id),
			audio.MAX_FILE_BYTES,
		)
		defer delete(added)
		testing.expect(t, problem == "" && string(added) == string(data))
		dispatch(e, {op = .Undo})
	}
	return true
}
