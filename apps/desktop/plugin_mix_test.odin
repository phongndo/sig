package main

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"
import s "vendor:sdl3"

@(test)
plugin_mix_validation :: proc(t: ^testing.T) {
	valid := Plugin_Reply {
		ok                 = true,
		format             = "clap",
		id                 = "fx",
		output             = "wet.wav",
		track              = "bus",
		revision           = 3,
		tap                = "post-fader",
		sample_rate        = RATE,
		input_frames       = RATE,
		latency_frames     = 12,
		tail_frames        = 24,
		rendered_frames    = RATE + 32,
		in_mix             = true,
		mix_latency_frames = 0,
		mix_tail_frames    = 8,
	}
	job := Plugin_Job {
		task     = .Print,
		format   = "clap",
		id       = "fx",
		output   = "wet.wav",
		track    = "bus",
		revision = 3,
		in_mix   = true,
		reply    = valid,
	}
	testing.expect_value(t, plugin_validate(&job), "")
	for i in 0 ..< 10 {
		job.reply = valid
		r := &job.reply
		switch i {
		case 0:
			r.in_mix = nil
		case 1:
			r.in_mix = false
		case 2:
			r.mix_latency_frames = nil
		case 3:
			r.mix_latency_frames = -1
		case 4:
			r.mix_latency_frames = audio.MAX_COMPENSATION_FRAMES + 1
		case 5:
			r.mix_tail_frames = nil
		case 6:
			r.mix_tail_frames = -1
		case 7:
			r.mix_tail_frames = RATE * 600
		case 8:
			r.rendered_frames -= 8
		case 9:
			r.revision -= 1
		}
		testing.expect(t, plugin_validate(&job) != "", fmt.tprintf("invalid mix response %d", i))
	}
	job.reply = valid
	job.task = .Add
	testing.expect(t, plugin_validate(&job) != "")
	job.task = .Preview
	job.in_mix = false
	job.reply.mix_tail_frames = 0
	job.reply.rendered_frames -= 8
	testing.expect(t, plugin_validate(&job) != "")
}

// A 0.5 gain on this return is equivalent to a single half-level output
// trim. Use the ordinary native render as an independent PCM reference.
@(private)
plugin_test_in_mix :: proc(t: ^testing.T, e: ^Editor, c: ^Canvas, format: string) -> bool {
	p := e.current.project^
	p.tracks = slice.clone(p.tracks)
	defer delete(p.tracks)
	p.tracks[model.index(p.tracks, "parallel")].output_gain_db = -6.020599913279624
	path := fmt.tprintf("%s/reference-%s.wav", e.root, format)
	stats, err := audio.render(&p, e.root, path, RATE)
	if !testing.expect(t, err == "" && stats.peak > 0, err) {return false}
	ref, why := files.read(path, audio.MAX_FILE_BYTES)
	defer delete(ref)
	if !testing.expect_value(t, why, "") {return false}

	b := &e.plugin
	panel := plugin_panel(c)
	rev, focus := e.current.revision, e.space.focus
	key_event(e, {key = s.K_6, mod = s.KMOD_CTRL})
	if !testing.expect(t, b.active && b.scope == .InMix && e.space.focus == focus) {return false}
	c.mx, c.my = panel.x + 754, panel.y + 515
	testing.expect(t, draw(c, e) == plugin_action(.Listen))
	e.device = false
	testing.expect(t, draw(c, e).op == .None)
	e.device = true
	key_event(e, {key = s.K_RETURN, mod = s.KMOD_CTRL})
	testing.expect(
		t,
		b.job == nil &&
		b.status.hint_size > 0 &&
		!b.status.error &&
		b.active &&
		e.current.revision == rev,
	)
	key_event(e, {key = s.K_SPACE})
	if !testing.expect(t, b.job != nil && b.job.in_mix) {return false}
	// A reloaded document must reject a pending preview, including a race
	// where the renderer finished just before the UI polled the job.
	e.inode += 1
	rejected := plugin_wait(t, e, true)
	e.inode -= 1
	if !rejected || !testing.expect(t, b.staged == nil) {return false}
	key_event(e, {key = s.K_SPACE})
	if !plugin_wait(t, e) || !testing.expect(t, b.staged != nil && b.staged.in_mix) {return false}
	wet := b.staged
	data, problem := files.read(wet.output, audio.MAX_FILE_BYTES)
	defer delete(data)
	if !testing.expect(
		t,
		problem == "" && string(data) == string(ref),
		"In mix must replace the selected bus exactly once",
	) {return false}
	if dst := os.get_env("SIG_PLUGIN_MIX_SNAPSHOT", context.temp_allocator);
	   dst != "" && format == "vst3" {
		c.mx, c.my = 0, 0
		draw(c, e)
		testing.expect(t, screenshot(c, dst))
	}
	if dst := os.get_env("SIG_PLUGIN_MIX_2X_SNAPSHOT", context.temp_allocator);
	   dst != "" && format == "vst3" {
		w, h, scale := c.w, c.h, int(c.scale)
		if !testing.expect(t, configure_snapshot(c, 1060, 680, 2)) {return false}
		c.mx, c.my = 0, 0
		draw(c, e)
		testing.expect(t, screenshot(c, dst))
		if !testing.expect(t, configure_snapshot(c, w, h, scale)) {return false}
	}
	key_event(e, {key = s.K_RETURN, mod = s.KMOD_CTRL | s.KMOD_SHIFT})
	if !plugin_wait(t, e) {return false}
	name := strings.trim_prefix(string(b.status.hint[:b.status.hint_size]), "Printed ")
	printed, issue := files.read(fmt.tprintf("%s/%s", e.root, name), audio.MAX_FILE_BYTES)
	defer delete(printed)
	if !testing.expect(
		t,
		strings.has_prefix(name, "renders/mix-") &&
		issue == "" &&
		string(printed) == string(data) &&
		b.staged == wet &&
		e.current.revision == rev,
	) {return false}
	if !audition_test_pass(t, e, c, format, ref) {return false}
	c.mx, c.my = panel.x + PLUGIN_SPLIT + 284, panel.y + 457
	a := draw(c, e)
	if !testing.expect_value(t, a, plugin_action(.Scope, 0)) {return false}
	plugin_press(c, e, a, false, false)
	return testing.expect(
		t,
		b.scope == .Solo && b.staged == nil && b.input == .Track && e.space.focus == focus,
	)
}
