package main

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import ws "../../src/workspace"
import "core:fmt"
import "core:os"
import "core:testing"
import "core:thread"
import "core:time"
import s "vendor:sdl3"
import "vendor:sdl3/ttf"

@(test)
source_print_reply :: proc(t: ^testing.T) {
	valid := Plugin_Job {
		task = .Print,
		source_print = true,
		track = "lead",
		format = "clap",
		id = "fx",
		revision = 5,
		output = "output.wav",
		reply = {
			ok = true,
			format = "clap",
			id = "fx",
			track = "lead",
			tap = "pre-insert",
			revision = 5,
			output = "output.wav",
			media_sha256 = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef",
			input_frames = 60,
			sample_rate = RATE,
			tail_frames = 12,
			rendered_frames = 72,
		},
	}
	testing.expect_value(t, plugin_validate(&valid), "")
	for i in 0 ..< 12 {
		j := valid
		switch i {
		case 0:
			j.reply.tap = "post-fader"
		case 1:
			j.reply.clipped_frames = 1
		case 2:
			j.reply.media_sha256 = ""
		case 3:
			j.reply.media_sha256 = "broken"
		case 4:
			j.reply.lane = "song"
		case 5:
			j.reply.revision -= 1
		case 6:
			j.reply.sample_rate = 44100
		case 7:
			j.settings = "1=0.5"
		case 8:
			j.reply.input_frames = 600 * RATE
			j.reply.rendered_frames = j.reply.input_frames + j.reply.tail_frames
		case 9:
			j.reply.clipped_frames = -1
		case 10:
			j.reply.output = "other.wav"
		case 11:
			j.reply.in_mix = true
		}
		testing.expectf(t, plugin_validate(&j) != "", "accepted bad source print %d", i)
	}
}

// Only the synthetic catalog and CLI supplied by the test harness.
// The release runner opts in separately for a compatible packaged CLI.
@(test)
plugin_source_print :: proc(t: ^testing.T) {
	when #config(SIG_LISTEN_SMOKE, false) {
		if os.get_env("SIG_TEST_PRINT", context.temp_allocator) != "1" {return}
	} else when !#config(SIG_PLUGIN_TEST, false) {return}
	dir := os.get_env("SIG_PLUGIN_DIR", context.temp_allocator)
	if !testing.expect(t, os.is_absolute_path(dir)) {return}
	when #config(SIG_LISTEN_SMOKE, false) {
		if !testing.expect(
			t,
			os.exists(fmt.tprintf("%s/Sig Test.clap", dir)) &&
			os.exists(fmt.tprintf("%s/Sig Test.vst3", dir)),
		) {return}
	} else {
		if !testing.expect(
			t,
			os.is_absolute_path(os.get_env("SIG_CLI", context.temp_allocator)) &&
			os.exists(fmt.tprintf("%s/Trusted clap.clap", dir)) &&
			os.exists(fmt.tprintf("%s/Trusted vst3.vst3", dir)),
		) {return}
	}
	s.SetHintWithPriority(s.HINT_VIDEO_DRIVER, "dummy", .OVERRIDE)
	s.SetHintWithPriority(s.HINT_RENDER_DRIVER, "software", .OVERRIDE)
	if !testing.expect(t, s.Init({.VIDEO})) {return}
	defer s.Quit()
	if !testing.expect(t, ttf.Init()) {return}
	defer ttf.Quit()
	c: Canvas
	defer close_canvas(&c)
	if !testing.expect(t, open_canvas(&c, true)) {return}
	for kind, i in ([2]string{"clap", "vst3"}) {
		if !testing.expect(
			t,
			configure_snapshot(&c, 1060 if i == 0 else 1440, 680 if i == 0 else 900, i + 1),
		) {return}
		print_desk(t, &c, dir, kind)
	}
}

@(private = "file")
print_shot :: proc(t: ^testing.T, c: ^Canvas, e: ^Editor, kind, name: string) {
	path: string
	when #config(SIG_LISTEN_SMOKE, false) {
		if name != "active" {return}
		dir := os.get_env("SIG_PLUGIN_DIR", context.temp_allocator)
		path = fmt.tprintf("%s/%s-source-print.png", dir, kind)
	} else {
		dir := os.get_env("SIG_SOURCE_PRINT_SNAPSHOTS", context.temp_allocator)
		if dir == "" {return}
		path = fmt.tprintf("%s/%s-%s.png", dir, kind, name)
	}
	draw(c, e)
	testing.expect(t, screenshot(c, path))
}

@(private = "file")
print_fixture :: proc(t: ^testing.T, e: ^Editor, kind: string) -> bool {
	b := &e.plugin
	plugin_text(e, kind)
	stem := "Sig Test" if #config(SIG_LISTEN_SMOKE, false) else fmt.tprintf("Trusted %s", kind)
	item := plugin_item(b)
	if !testing.expect(
		t,
		b.files.count == 1 && item != nil && item.basename == fmt.tprintf("%s.%s", stem, kind),
	) {return false}
	plugin_key(e, {key = s.K_RETURN})
	return true
}

@(private = "file")
print_desk :: proc(t: ^testing.T, c: ^Canvas, dir, kind: string) {
	e := new(Editor)
	defer free(e)
	e.root = fmt.tprintf("%s/Print-%s.sigproj", dir, kind)
	e.manifest = fmt.tprintf("%s/project.json", e.root)
	defer close_editor(e)
	if !testing.expect(t, request(e, "new", `{"name":"Autumn sky"}`) && refresh(e, true)) {return}
	if !testing.expect(
		t,
		edit(
			e,
			`{"op":"track.create","id":"lead","name":"Electric piano"},
{"op":"track.create","id":"room","name":"Room"},
{"op":"mixer.set","track":"lead","gain_db":-6,"pan":0.25},
{"op":"mixer.send","track":"lead","output":"room","gain_db":-12},
{"op":"effect.insert","track":"lead","id":"fx","kind":"compressor","asset":""},
{"op":"parameter.set","effect":"fx","name":"threshold_db","value":-38},
{"op":"sound.create","id":"keys","name":"Keys","kind":"keys-v1"},
{"op":"pattern.create","id":"part","name":"Chorus","bars":1},
{"op":"note.insert","id":"a","pattern":"part","sample":"keys","tick":0,"duration":480,"key":60,"velocity":92},
{"op":"clip.insert","track":"lead","id":"lead","pattern":"part","tick":0}`,
		),
		string(e.hint[:e.hint_size]),
	) {return}
	e.writes.enabled = true
	use_layout(e, ws.preset(.Studio))
	select_clip(e, 0)
	reveal_panel(e, .Mixer)
	mix_focus(e, 0)
	c.mx, c.my = -1, -1
	draw(c, e)
	key_event(e, {key = s.K_P})
	if !testing.expect(t, e.mix.page == .Source) {return}
	print_shot(t, c, e, kind, "source")
	key_event(e, {key = s.K_RETURN})
	if !plugin_wait(t, e) {return}
	b := &e.plugin
	if !testing.expect(
		t,
		b.active && b.input == .Track && b.scope == .Source && listen_id(&b.track) == "lead",
	) {return}
	if !print_fixture(t, e, kind) {return}
	if !plugin_wait(t, e) ||
	   !testing.expect(t, plugin_ready(b) && source_problem(e) != "") {return}
	plugin_set(b, 0, 0.5)
	if !check_source_listen(t, c, e, kind) {return}
	plugin_key(e, {key = s.K_S, mod = TEST_PRIMARY | s.KMOD_SHIFT})
	plugin_text(e, "Studio tape")
	plugin_key(e, {key = s.K_RETURN})
	if !plugin_wait(t, e) ||
	   !testing.expect(
			   t,
			   len(e.current.project.plugin_presets) == 1 &&
			   b.page.capture != nil &&
			   source_problem(e) == "",
		   ) {return}
	shortcut := s.KeyboardEvent {
		key = s.K_F,
		mod = TEST_PRIMARY | s.KMOD_SHIFT,
	}
	plugin_cycle_track(e, 1)
	plugin_key(e, shortcut)
	testing.expect(t, b.job == nil && b.status.error)
	plugin_cycle_track(e, -1)
	key_event(e, {key = s.K_6, mod = TEST_PRIMARY})
	plugin_key(e, shortcut)
	testing.expect(t, b.job == nil && b.status.error)
	key_event(e, {key = s.K_8, mod = TEST_PRIMARY})
	testing.expect(t, b.scope == .Source)
	plugin_key(e, {key = s.K_RETURN, mod = TEST_PRIMARY | s.KMOD_SHIFT})
	testing.expect(t, b.job == nil)
	plugin_set(b, 0, 0.75)
	plugin_key(e, shortcut)
	testing.expect(t, b.job == nil && b.status.error)
	plugin_set(b, 0, 0.5)
	box := source_box(plugin_panel(c))
	c.mx, c.my = box.x + 20, box.y + 12
	a := draw(c, e)
	if !testing.expect_value(t, a, plugin_action(.SourcePrint)) {return}
	print_shot(t, c, e, kind, "print")
	rev := e.current.revision
	// A changed control invalidates the job even when put back before poll.
	plugin_key(e, shortcut)
	if !testing.expect(t, b.job != nil && b.job.source_print) {return}
	plugin_set(b, 0, 0.75)
	plugin_set(b, 0, 0.5)
	if !plugin_wait(t, e, true) ||
	   !testing.expect(
			   t,
			   b.active &&
			   b.overrides == 0 &&
			   e.current.revision == rev &&
			   len(e.current.project.prints) == 0,
		   ) {return}
	if kind == "clap" {plugin_press(c, e, a, false, false)} else {plugin_key(e, shortcut)}
	if !testing.expect(t, b.job != nil && b.job.source_print && b.job.settings == "") {return}
	if !plugin_wait(t, e) {return}
	p := e.current.project
	if !testing.expect(
		t,
		!e.error && !b.active && e.current.revision == rev + 1 && len(p.prints) == 1,
		string(e.hint[:e.hint_size]),
	) {return}
	testing.expect(
		t,
		p.prints[0].track == "lead" &&
		p.prints[0].preset == p.plugin_presets[0].id &&
		model.preset_in_use(p, p.plugin_presets[0].id),
	)
	testing.expect(
		t,
		len(p.clips) == 1 &&
		len(p.samples) == 1 &&
		len(p.effects) == 1 &&
		len(p.routes) == 1 &&
		p.tracks[0].gain_db == -6 &&
		p.tracks[0].pan == 0.25,
	)
	testing.expect(t, e.current.plan != nil && e.current.plan.prints[0] == .Active)
	c.mx, c.my = -1, -1
	print_shot(t, c, e, kind, "active")
	// Rehearsing the same effect over a committed print must read the
	// original source exactly once. Compare the entire routed stereo mix.
	path_ref := fmt.tprintf("%s/reference-%s.wav", dir, kind)
	stats, problem := audio.render(p, e.root, path_ref, RATE)
	if !testing.expect(t, problem == "" && stats.peak > 0, problem) {return}
	ref, issue := files.read(path_ref, audio.MAX_FILE_BYTES)
	defer delete(ref)
	if !testing.expect_value(t, issue, "") {return}
	key_event(e, {key = s.K_RETURN})
	if !plugin_wait(t, e) || !print_fixture(t, e, kind) || !plugin_wait(t, e) {return}
	plugin_key(e, {key = s.K_P, mod = TEST_PRIMARY})
	plugin_key(e, {key = s.K_RETURN})
	if !plugin_wait(t, e) || !testing.expect_value(t, source_problem(e), "") {return}
	e.device = true
	if !audition_test_pass(t, e, c, kind, ref) {return}
	e.device = false
	plugin_close(e)
	key_event(e, {key = s.K_ESCAPE})
	if !testing.expect(t, e.mix.page == .Channel) {return}
	print_shot(t, c, e, kind, "channel")
	r := e.space.geometry.panel_rects[.Mixer]
	v := enter_panel(c, .Mixer, r, false)
	_, panel, _ := mixer_geometry(c, e, layout(c, e))
	leave_panel(c, v, false)
	c.mx, c.my = r.x + panel.x - SIDE + panel.w - 75, r.y + panel.y + 46
	hit := draw(c, e)
	if !testing.expect(t, hit == mix_button(.Source, int(Source_Action.Show), 0)) {return}
	panel_press(c, e, hit, false, false, {})
	release(e)
	if !testing.expect(t, e.mix.page == .Source) {return}
	c.mx, c.my = r.x + panel.x - SIDE + panel.w / 2, r.y + panel.y + 158
	hit = draw(c, e)
	if !testing.expect(t, hit == mix_button(.Source, int(Source_Action.Bypass), 0)) {return}
	panel_press(c, e, hit, false, false, {})
	release(e)
	if !testing.expect(
		t,
		wait_edits(e) &&
		e.current.project.prints[0].bypassed &&
		e.current.plan.prints[0] == .Bypassed,
	) {return}
	key_event(e, {key = s.K_B})
	if !testing.expect(t, wait_edits(e) && !e.current.project.prints[0].bypassed) {return}
	key_event(e, {key = s.K_DELETE})
	if !testing.expect(
		t,
		wait_edits(e) && len(e.current.project.prints) == 0 && len(e.current.project.clips) == 1,
	) {return}
	key_event(e, {key = s.K_Z, mod = TEST_PRIMARY})
	if !testing.expect(
		t,
		wait_edits(e) && len(e.current.project.prints) == 1 && e.current.plan.prints[0] == .Active,
	) {return}
	if !testing.expect(
		t,
		edit(e, `{"op":"clip.move","id":"lead","track":"lead","tick":48}`) &&
		wait_edits(e) &&
		e.current.plan != nil &&
		e.current.plan.prints[0] == .Stale,
	) {return}
	c.mx, c.my = -1, -1
	print_shot(t, c, e, kind, "stale")
	key_event(e, {key = s.K_B})
	if !testing.expect(t, wait_edits(e) && e.current.project.prints[0].bypassed) {return}
	// Reprint after an edit. Preserve the bypassed print if a different,
	// equally long recording replaces the worker's file before handoff.
	rev = e.current.revision
	key_event(e, {key = s.K_RETURN})
	if !plugin_wait(t, e) {return}
	if !print_fixture(t, e, kind) {return}
	if !plugin_wait(t, e) {return}
	plugin_key(e, {key = s.K_P, mod = TEST_PRIMARY})
	plugin_key(e, {key = s.K_RETURN})
	if !plugin_wait(t, e) || !testing.expect_value(t, source_problem(e), "") {return}
	plugin_key(e, shortcut)
	if !testing.expect(t, b.worker != nil) {return}
	start := time.tick_now()
	for !thread.is_done(b.worker) &&
	    time.tick_since(start) < 10 * time.Second {time.sleep(time.Millisecond)}
	if !testing.expect(t, thread.is_done(b.worker) && b.job.saved != "") {return}
	path := fmt.tprintf("%s/%s", e.root, b.job.saved)
	wav, err := files.read(path, 1 << 20)
	defer delete(wav)
	if !testing.expect(t, err == "" && len(wav) > 44, err) {return}
	wav[44] ~= 1
	if !testing.expect_value(t, files.publish(path, wav, true), "") {return}
	if !plugin_wait(t, e) {return}
	testing.expect(
		t,
		e.error &&
		e.current.revision == rev &&
		e.current.project.prints[0].bypassed &&
		os.exists(path),
		string(e.hint[:e.hint_size]),
	)
}

// Drive the real worker without a physical audio device. No saved state is
// required to audition. Changing scope must retire this exact monitor pass.
@(private = "file")
check_source_listen :: proc(t: ^testing.T, c: ^Canvas, e: ^Editor, kind: string) -> bool {
	b := &e.plugin
	e.device = true
	defer e.device = false
	defer monitor_reap(e, true)
	panel := plugin_panel(c)
	focus := e.space.focus
	key_event(e, {key = s.K_5, mod = TEST_PRIMARY})
	if !testing.expect(t, b.scope == .Solo) {return false}
	c.mx, c.my = panel.x + PLUGIN_SPLIT + 396, panel.y + 456
	hit := draw(c, e)
	if !testing.expect_value(t, hit, plugin_action(.Scope, int(Track_Scope.Source))) {return false}
	plugin_press(c, e, hit, false, false)
	if !testing.expect(
		t,
		b.scope == .Source && b.controls && e.space.focus == focus,
	) {return false}
	c.mx, c.my = panel.x + 654, panel.y + 515
	if !testing.expect(t, draw(c, e).op == .None) {return false}
	c.mx = panel.x + 751
	hit = draw(c, e)
	if !testing.expect_value(t, hit, plugin_action(.Listen)) {return false}
	print_shot(t, c, e, kind, "ready")
	plugin_press(c, e, hit, false, false)
	start := time.tick_now()
	for monitor_view(e).active &&
	    !monitor_view(e).ready &&
	    time.tick_since(start) < 10 * time.Second {
		monitor_update(e)
		time.sleep(time.Millisecond)
	}
	if !testing.expect(
		t,
		monitor_view(e).ready &&
		e.monitor.job.preinsert &&
		e.monitor.job.lane == "" &&
		e.monitor.job.armed == nil,
		string(b.status.hint[:b.status.hint_size]),
	) {return false}
	print_shot(t, c, e, kind, "listen")
	for value in ([2]f64{0.75, 0.5}) {
		plugin_set(b, 0, value)
		monitor_update(e)
		if !testing.expect(
			t,
			e.monitor.serial == b.parameter_serial && e.monitor.sent[0] == value,
		) {return false}
	}
	key_event(e, {key = s.K_B, mod = TEST_PRIMARY})
	if !testing.expect(t, monitor_view(e).bypassed) {return false}
	key_event(e, {key = s.K_F, mod = TEST_PRIMARY | s.KMOD_SHIFT})
	if !testing.expect(t, b.job == nil && b.status.error) {return false}
	key_event(e, {key = s.K_6, mod = TEST_PRIMARY})
	if !testing.expect(
		t,
		b.scope == .InMix && e.monitor.stopping && !audition_current(e, e.monitor.job),
	) {return false}
	key_event(e, {key = s.K_8, mod = TEST_PRIMARY})
	return testing.expect(
		t,
		b.scope == .Source && e.space.focus == focus && e.current.revision == b.revision,
	)
}
