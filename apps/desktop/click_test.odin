package main

import "../../src/audio"
import "../../src/ipc"
import "../../src/model"
import "core:sync"
import "core:testing"

@(private)
silent_click_buffer :: proc(out: [][2]f32) -> bool {
	for v in out {if v.x != 0 || v.y != 0 {return false}}
	return true
}

@(test)
click_grid :: proc(t: ^testing.T) {
	tempo :: 137_231
	rates := []int{8000, 44100, RATE, 96000, 192000}
	for rate in rates {
		n := model.frame(5 * model.PPQ, tempo, rate)
		all := make([][2]f32, n)
		defer delete(all)
		click_span(all, 0, tempo, rate, 1)
		// Reconstruct the same absolute interval in irregular chunks.
		block: [1024][2]f32
		for pos := 0; pos < n; {
			count := min(n - pos, 1 + (pos * 73) % len(block))
			block = {}
			click_span(block[:count], pos, tempo, rate, 1)
			for v, i in block[:count] {
				if v != all[pos + i] || v.x != v.y {
					testing.expectf(t, false, "click changed at frame %d, %d Hz", pos + i, rate)
					return
				}
			}
			pos += count
		}
		peaks: [5]f32
		for &peak, i in peaks {
			on := model.frame(i * model.PPQ, tempo, rate)
			next := model.frame((i + 1) * model.PPQ, tempo, rate)
			testing.expect(t, all[on].x > 0)
			for v in all[on:on + rate / 50] {peak = max(peak, abs(v.x))}
			testing.expect(t, silent_click_buffer(all[on + rate / 50:next]))
		}
		testing.expect(t, peaks[0] == peaks[4] && peaks[0] > peaks[1] && peaks[0] <= 1)
		testing.expect(t, peaks[1] == peaks[2] && peaks[2] == peaks[3])
	}
}

@(test)
click_transport :: proc(t: ^testing.T) {
	rt := new(Playback)
	defer free(rt)
	plan := audio.Plan {
		rate        = RATE,
		tempo_milli = 120_000,
		frames      = 96_000,
		length      = 96_000,
	}
	s := Snapshot {
		plan = &plan,
	}
	publish(rt, &s)
	out, want: [1024][2]f32
	transport_play(rt)
	process(rt, out[:])
	testing.expect_value(t, click_view(rt), Click_View{false, -18})
	testing.expect(t, silent_click_buffer(out[:]))
	click_set(rt, true, -12)
	transport_seek(rt, 24_000 - 47)
	process(rt, out[:])
	click_span(want[:], 24_000 - 47, 120_000, RATE, 1)
	testing.expect(t, silent_click_buffer(out[:47]) && out[47].x > 0)
	testing.expect(t, abs(out[58].x / want[58].x - 0.25118864) < 1e-6)
	transport_pause(rt)
	process(rt, out[:])
	testing.expect(t, silent_click_buffer(out[:]))
	// Swap to half the tempo at a partial beat. Its phase must double.
	transport_seek(rt, 24_000 + 13)
	process(rt, out[:])
	slower := audio.Plan {
		rate        = RATE,
		tempo_milli = 60_000,
		frames      = 192_000,
		length      = 192_000,
	}
	second := Snapshot {
		plan = &slower,
	}
	publish(rt, &second)
	click_set(rt, true, 0)
	transport_play(rt)
	process(rt, out[:])
	want = {}
	click_span(want[:], 48_000 + 26, 60_000, RATE, 1)
	testing.expect(t, out == want && out[0].x != 0)
	// A two-tick loop around beat two wraps repeatedly in one block.
	sync.atomic_store(&rt.loop_ticks, u64(959) << 32 | 961)
	transport_seek(rt, 0)
	process(rt, out[:])
	want = {}
	click_span(want[:100], 47_950, 60_000, RATE, 1)
	for v, i in out {testing.expect(t, v == want[i % 100])}
	click_toggle(rt)
	process(rt, out[:])
	testing.expect(t, silent_click_buffer(out[:]))
	testing.expect_value(t, click_view(rt), Click_View{false, 0})
	click_toggle(rt)
	process(rt, out[:])
	for v, i in out {testing.expect(t, v == want[(i + 2 * len(out)) % 100])}
	// Rendering directly through the export path remains silent.
	cursor: audio.Cursor
	audio.process(&slower, &cursor, out[:], false)
	testing.expect(t, silent_click_buffer(out[:]))
}

@(private)
click_record :: proc(rt: ^Playback, tick, tempo: int) {
	frame := model.frame(tick, tempo, RATE)
	click_arm(&rt.click.anchor, sync.atomic_load(&rt.click.anchor.word), frame, tempo)
}

@(test)
click_take :: proc(t: ^testing.T) {
	rt := new(Playback)
	defer free(rt)
	out, ref: [512][2]f32
	click_set(rt, true, 0)
	process(rt, out[:])
	testing.expect(t, silent_click_buffer(out[:]))
	click_record(rt, model.PPQ - 1, 120_000)
	process(rt, out[:])
	click_span(ref[:], 23_975, 120_000, RATE, 1)
	testing.expect(t, out == ref && out[25].x > 0)
	click_record_stop(rt)
	click_record(rt, model.PPQ - 1, 120_000)
	process(rt, out[:])
	testing.expect(t, out == ref)
	click_record_stop(rt)
	process(rt, out[:])
	testing.expect(t, silent_click_buffer(out[:]))
	// During a take, follow the rolling cursor and continue through a
	// one-shot EOF without skipping the end of the current callback.
	plan := audio.Plan {
		rate        = RATE,
		tempo_milli = 120_000,
		frames      = 24_000,
		length      = 24_000,
	}
	slot := Snapshot {
		plan = &plan,
	}
	publish(rt, &slot)
	sync.atomic_store(&rt.once, true)
	transport_seek(rt, 23_975)
	transport_play(rt)
	click_record(rt, 0, 120_000)
	process(rt, out[:])
	testing.expect(t, !transport_running(rt) && out == ref)
	process(rt, out[:])
	ref = {}
	click_span(ref[:], 23_975 + len(out), 120_000, RATE, 1)
	testing.expect(t, out == ref && out[0].x != 0)
	click_record_stop(rt)
	transport_seek(rt, 23_975)
	transport_play(rt)
	process(rt, out[:])
	testing.expect(t, silent_click_buffer(out[:]))
}

@(test)
click_remote :: proc(t: ^testing.T) {
	e := new(Editor)
	defer free(e)
	p := model.Project {
		tempo_milli = 120_000,
	}
	slot := Snapshot {
		project  = &p,
		revision = 7,
	}
	e.current = &slot
	r := transport_request(
		e,
		{request_id = "enable", op = .Click, expected_revision = 7, enabled = true, db = -21},
	)
	testing.expect(t, r.ok && r.revision == 7 && r.state.click == ipc.Click_State{true, -21})
	r = transport_request(
		e,
		{request_id = "stale", op = .Click, expected_revision = 2, enabled = false},
	)
	testing.expect(t, !r.ok)
	r = transport_request(e, {request_id = "level", op = .Click, db = -30})
	testing.expect(t, r.ok && r.state.click == ipc.Click_State{true, -30})
	r = transport_request(e, {request_id = "off", op = .Click, enabled = false})
	testing.expect(t, r.ok && r.state.click == ipc.Click_State{false, -30})
	r = transport_request(e, {request_id = "status", op = .Status})
	testing.expect(t, r.ok && r.state.click == nil && !r.state.playing)
}
