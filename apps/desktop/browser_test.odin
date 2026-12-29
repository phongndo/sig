package main

import "../../src/audio"
import lib "../../src/library"
import "core:fmt"
import "core:os"
import "core:testing"
import "core:time"
import s "vendor:sdl3"

@(private = "file")
settle_browser :: proc(t: ^testing.T, e: ^Editor) -> bool {
	deadline := time.tick_add(time.tick_now(), 3 * time.Second)
	for time.tick_diff(time.tick_now(), deadline) > 0 {
		browser_tick(e)
		if e.browser.worker == nil {return true}
		time.sleep(time.Millisecond)
	}
	return testing.expect(t, false, "sample browser worker did not finish")
}

@(test)
sample_browser :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-browser-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e := Editor {
		root = fmt.aprintf("%s/Test.sigproj", dir),
		manifest = fmt.aprintf("%s/Test.sigproj/project.json", dir),
		browser = {dir = fmt.aprintf("%s/Sounds", dir), rows = 1},
		owned_root = true,
		device = true,
		bars = 8,
	}
	defer close_editor(&e)
	if !testing.expect(t, request(&e, "new", `{"name":"Test"}`) && refresh(&e, true)) {return}
	raw := audio.fixture()
	defer delete(raw)
	for path in ([]string{"Kick.wav", "Rim.wav", "Snare.wav"}) {
		if !testing.expect_value(t, lib.save(e.browser.dir, path, raw), "") {return}
	}
	before := e.current
	b := &e.browser
	browser_action(&e, {op = .OpenLibrary})
	if !settle_browser(t, &e) ||
	   !testing.expect(t, b.library && b.searching && b.list != nil) {return}
	testing.expect_value(t, b.list.count, 3)
	testing.expect_value(t, b.row, -1)
	browser_wheel(&e, -1)
	testing.expect_value(t, b.first, 1)
	// Filter while work is pending. A result from a former selection cannot
	// reach the audio thread or touch the project's current sample.
	testing.expect(t, browser_key(&e, {key = s.K_DOWN}))
	browser_text(&e, "SN")
	if !settle_browser(t, &e) {return}
	testing.expect(t, e.rt.preview_pending == nil && b.list.count == 1 && b.row == -1)
	browser_text(&e, "ä")
	testing.expect_value(t, b.list.count, 0)
	browser_key(&e, {key = s.K_BACKSPACE})
	testing.expect_value(t, b.list.count, 1)
	browser_key(&e, {key = s.K_ESCAPE})
	testing.expect(t, b.searching && b.list.count == 3)
	for _ in 0 ..< 3 {browser_key(&e, {key = s.K_DOWN})}
	if !settle_browser(t, &e) {return}
	testing.expect_value(t, browser_selected(b), "Snare.wav")
	testing.expect(
		t,
		e.current == before && e.rt.preview_pending != nil && e.current.revision == 0,
	)
	buf: [257][2]f32
	process(&e.rt, buf[:])
	testing.expect(t, e.rt.preview_active != nil && e.rt.preview_cursor.frame > 0)
	browser_key(&e, {key = s.K_RETURN, repeat = true})
	testing.expect(t, e.current == before)
	browser_key(&e, {key = s.K_RETURN})
	if !testing.expect(
		t,
		!b.library &&
		!b.searching &&
		e.current.revision == 1 &&
		len(e.current.project.samples) == 1,
	) {return}
	testing.expect_value(t, e.current.project.samples[0].name, "Snare.wav")
	testing.expect(t, os.remove(fmt.tprintf("%s/Snare.wav", b.dir)) == nil)
	browser_action(&e, {op = .BrowserAction, delta = int(Browser_Op.Save)})
	testing.expect(
		t,
		!e.error && e.current.revision == 1 && os.exists(fmt.tprintf("%s/Snare.wav", b.dir)),
	)
	browser_action(&e, {op = .BrowserAction, delta = int(Browser_Op.Save)})
	testing.expect(t, e.error && e.current.revision == 1)
	browser_action(&e, {op = .OpenLibrary})
	if !settle_browser(t, &e) {return}
	browser_action(&e, {op = .BrowserAction, delta = int(Browser_Op.Hear), row = 0})
	browser_reset(&e)
	if !settle_browser(t, &e) {return}
	testing.expect(t, !b.library && !b.searching && e.rt.preview_pending == nil)
	testing.expect(t, !browser_key(&e, {key = s.K_RETURN}))
	// close_editor must join even with a pending scan.
	browser_action(&e, {op = .OpenLibrary})
}
