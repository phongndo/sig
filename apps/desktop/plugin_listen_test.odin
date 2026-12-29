package main

import "../../src/model"
import bridge "../../src/monitor"
import "core:os"
import "core:testing"
import s "vendor:sdl3"

// The existing dense modal fixture supplies two scrollable lists. Add an
// active audition on a hybrid class to exercise focus and key routing with
// a private bridge page, without opening a device or loading any module.
@(private)
plugin_listen_controls :: proc(t: ^testing.T, c: ^Canvas, e: ^Editor, p: ^bridge.Page) {
	b := &e.plugin
	panel := plugin_panel(c)
	b.page.reply.has_note_input = true
	b.params.query.active = true
	b.status = {}
	job := Monitor_Job {
		audition = true,
		region = {page = p},
		base = e.current,
	}
	restart := proc(e: ^Editor, j: ^Monitor_Job) {
		j.region.page^ = {
			audition  = true,
			total     = RATE * 600,
			wet       = 1000,
			latency   = 4096,
			underruns = 1,
		}
		e.monitor = {
			job      = j,
			source   = e.plugin.page,
			ready    = true,
			position = RATE * 123 + RATE / 2,
		}
	}
	restart(e, &job)
	defer {e.monitor = {}}
	a: Action
	c.mx, c.my = panel.x + 751, panel.y + 515
	plugin_draw(c, e, &a)
	testing.expect_value(t, a, plugin_action(.Listen))
	c.mx, c.my = 0, 0
	plugin_draw(c, e, &a)
	if path := os.get_env("SIG_PLUGIN_LISTEN_SNAPSHOT", context.temp_allocator);
	   path != "" && c.scale == 1 {
		testing.expect(t, screenshot(c, path))
	}
	c.mx, c.my = panel.x + 69, panel.y + 511
	plugin_draw(c, e, &a)
	testing.expect_value(t, a, plugin_action(.Bypass))
	plugin_press(c, e, a, false, false)
	testing.expect(t, monitor_view(e).bypassed)
	c.mx, c.my = 0, 0
	plugin_draw(c, e, &a)
	if path := os.get_env("SIG_PLUGIN_BYPASS_SNAPSHOT", context.temp_allocator);
	   path != "" && c.scale == 2 {
		testing.expect(t, screenshot(c, path))
	}
	key_event(e, {key = s.K_B, mod = s.KMOD_GUI, repeat = true})
	testing.expect(t, monitor_view(e).bypassed)
	key_event(e, {key = s.K_B, mod = s.KMOD_CTRL})
	testing.expect(t, !monitor_view(e).bypassed)
	for x in ([2]int{530, 768}) {
		c.mx, c.my = panel.x + x, panel.y + 102
		plugin_draw(c, e, &a)
		testing.expect(t, a.op == .None)
	}
	key_event(e, {key = s.K_S, mod = s.KMOD_GUI | s.KMOD_SHIFT})
	testing.expect(t, b.bank.mode == .Closed && !b.choosing && !p.capture)
	testing.expect(t, !plugin_begin_choice(e, .PluginSave) && !b.choosing)
	c.mx, c.my = panel.x + 356, panel.y + 102
	plugin_draw(c, e, &a)
	testing.expect_value(t, a, plugin_action(.Search, 1))
	plugin_press(c, e, a, false, false)
	key_event(e, {key = s.K_Z})
	plugin_text(e, "z")
	testing.expect_value(t, rename_text(&b.params.query), "z")
	key_event(e, {key = s.K_BACKSPACE})
	testing.expect(t, b.params.query.buf_len == 0 && b.params.count > 0)
	key_event(e, {key = s.K_RIGHT})
	testing.expect(t, b.values[0] > 0)
	key_event(e, {key = s.K_RETURN})
	plugin_text(e, "0.72")
	key_event(e, {key = s.K_RETURN})
	testing.expect_value(t, b.values[0], 0.72)
	testing.expect(t, !p.stop && p.note_epoch == 0 && p.keyboard.write == 0 && p.midi.write == 0)
	key_event(e, {key = s.K_RETURN})
	plugin_text(e, "-")
	key_event(e, {key = s.K_ESCAPE})
	testing.expect(t, p.stop && b.active && !b.number.active)
	restart(e, &job)
	key_event(e, {key = s.K_L, mod = s.KMOD_GUI})
	testing.expect(t, p.stop && b.active)
	restart(e, &job)
	key_event(e, {key = s.K_5, mod = s.KMOD_CTRL})
	testing.expect(t, p.stop && b.input == .Track && b.scope == .Solo)
	b.scope = .InMix
	previous := e.current.project.tracks
	defer e.current.project.tracks = previous
	e.current.project.tracks = []model.Track{{id = "bus"}, {id = "return"}}
	restart(e, &job)
	key_event(e, {key = s.K_RIGHT, mod = s.KMOD_ALT})
	testing.expect(t, p.stop && listen_id(&b.track) == "return")
	restart(e, &job)
	key_event(e, {key = s.K_TAB})
	testing.expect(t, p.stop && !b.controls)
	b.controls = true
	restart(e, &job)
	key_event(e, {key = s.K_P, mod = s.KMOD_CTRL})
	testing.expect(t, p.stop && b.bank.mode == .Browse && b.bank.live == {})
}
