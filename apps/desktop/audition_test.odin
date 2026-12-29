package main

import "../../src/audio"
import bridge "../../src/monitor"
import "core:fmt"
import "core:mem"
import "core:os"
import "core:sync"
import "core:testing"
import "core:time"
import s "vendor:sdl3"

// A short final buffer, a stale MIDI binding and abrupt shutdown all
// exercise the same entry point used by the device callback.
@(test)
finite_audition :: proc(t: ^testing.T) {
	e: Editor
	job := Monitor_Job {
		audition = true,
	}
	p := bridge.Page {
		audition = true,
		wet      = 1000,
		phase    = .Playing,
		total    = 113,
		write    = 113,
	}
	job.region.page = &p
	e.monitor.job = &job
	e.monitor.ready = true
	bridge.connect(&e.rt.audition, &p)
	for &v in p.samples[:113] {v = {0.5, -0.25}}
	sync.atomic_store(&e.rt.preview_trim, transmute(u32)f32(0.5))
	out: [65][2]f32
	{
		context.allocator, context.temp_allocator = mem.panic_allocator(), mem.panic_allocator()
		process(&e.rt, out[:])
	}
	testing.expect(t, out[0].x > 0 && out[0].x < out[31].x && out[64] == [2]f32{0.25, -0.125})
	testing.expect(t, p.read == 65 && p.underruns == 0)
	testing.expect(t, !monitor_key(&e, s.K_F, 47, true) && !monitor_key(&e, s.K_F, 47, false))
	monitor_panic(&e)
	testing.expect(t, p.note_epoch == 0 && p.keyboard.write == 0 && p.midi.write == 0)
	testing.expect(t, !bridge.midi(&e.rt.monitor, 0x7f4090))
	testing.expect(t, monitor_save(&e, job.region.name, "") != "")
	audition_bypass(&e)
	testing.expect(t, monitor_view(&e).bypassed && p.wet == 0)
	process(&e.rt, out[:])
	testing.expect(t, out[47].x == 0.25 && out[48].x < 0.25 && p.read == 113 && p.underruns == 0)
	monitor_stop(&e)
	testing.expect(t, p.stop && e.rt.audition.current == nil && !monitor_view(&e).active)
	process(&e.rt, out[:])
	testing.expect(t, out[0].x > 0 && out[31] == {} && bridge.quiescent(&e.rt.audition))
}

// Drive the actual IPC stream with irregular callbacks. Compare every
// sample, including the short final callback, against a native bus trim
// rendered by the normal offline mixer. No device or wall clock pacing.
@(private)
audition_test_pass :: proc(
	t: ^testing.T,
	e: ^Editor,
	c: ^Canvas,
	format: string,
	reference: []byte,
) -> bool {
	b := &e.plugin
	pcm, why := audio.parse_wave(reference)
	if !testing.expect_value(t, why, "") {return false}
	rev := e.current.revision
	frames := e.outputs.actual_frames
	e.outputs.actual_frames = 4096
	defer e.outputs.actual_frames = frames
	original_gain := sync.atomic_exchange(&e.rt.preview_trim, 0)
	defer sync.atomic_store(&e.rt.preview_trim, original_gain)
	transport_play(&e.rt)
	key_event(e, {key = s.K_L, mod = s.KMOD_CTRL})
	defer monitor_reap(e, true)
	if !testing.expect(t, monitor_view(e).audition && !transport_running(&e.rt)) {return false}
	quiet: [128][2]f32
	process(&e.rt, quiet[:])
	start := time.tick_now()
	pos, block := 0, 0
	out: [511][2]f32
	sizes := [?]int{511, 64, 128, 301, 17}
	snapped := false
	for time.tick_since(start) < 20 * time.Second {
		monitor_update(e)
		v := monitor_view(e)
		if !v.active {break}
		if !v.ready || pos == pcm.frames {time.sleep(time.Millisecond); continue}
		p := e.monitor.job.region.page
		if v.frames != pcm.frames ||
		   v.position != pos ||
		   p.underruns != 0 ||
		   e.rt.monitor.current != nil ||
		   e.monitor.job.armed != nil {
			testing.expectf(t, false, "Invalid listen state at %d: %v", pos, v)
			return false
		}
		if !snapped && pos > RATE && format == "vst3" {
			snapped = true
			if path := os.get_env("SIG_LISTEN_SNAPSHOT", context.temp_allocator); path != "" {
				c.mx, c.my = 0, 0
				draw(c, e)
				testing.expect(t, screenshot(c, path))
			}
		}
		n := sizes[block % len(sizes)]
		samples := min(n, pcm.frames - pos)
		if int(sync.atomic_load(&p.write)) - pos <
		   samples {time.sleep(500 * time.Microsecond); continue}
		process(&e.rt, out[:n])
		for sample, i in out[:samples] {
			amp := min(f32(pos + i + 1) / bridge.RAMP, 1)
			for x, ch in sample {
				y := audio.decode_channel(pcm.data[(pos + i) * 4 + ch * 2:], 2) * amp
				if !(abs(x - y) <= 1.01 / 32768) {
					testing.expectf(
						t,
						false,
						"Frame %d channel %d: %g expected %g",
						pos + i,
						ch,
						x,
						y,
					)
					return false
				}
			}
		}
		pos += samples
		block += 1
	}
	return testing.expect(
		t,
		pos == pcm.frames &&
		!monitor_view(e).active &&
		!b.status.error &&
		e.current.revision == rev &&
		!transport_running(&e.rt),
		fmt.tprintf(
			"Audition ended at %d/%d. %s",
			pos,
			pcm.frames,
			string(b.status.hint[:b.status.hint_size]),
		),
	)
}
