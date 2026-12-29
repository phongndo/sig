package main

import "../../src/model"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:testing"
import "core:time"
import s "vendor:sdl3"

// Isolate the arrangement from project I/O, audio and the window compositor.
benchmark_arrangement :: proc(t: ^testing.T, c: ^Canvas) {
	if !testing.expect(t, configure_snapshot(c, 1440, 900, 1)) {return}
	for cropped in ([2]bool{false, true}) {
		arena: vm.Arena
		defer vm.arena_destroy(&arena)
		p := arrangement_fixture(cropped, vm.arena_allocator(&arena))
		e := new(Editor)
		defer free(e)
		slot := Snapshot {
			project = &p,
		}
		e.current = &slot
		reset_marks(&e.marks, &p)
		defer delete(e.marks.patterns)
		defer delete(e.marks.storage)
		e.bars = 2 if cropped else 32
		e.start = 104 if cropped else 0
		c.mx, c.my = 0, 0
		v := enter_panel(c, .Arrangement, {0, 0, c.w, c.h}, true)
		defer leave_panel(c, v, true)
		times: [240]i64
		submit: [240]i64
		cold: [16]i64
		for i in -20 - len(cold) ..< len(times) {
			free_all(context.temp_allocator)
			c.labels = 0
			c.mx = LEFT + 16 + (i + 20) * 3
			e.frame = (e.start * 120 + (i + 20)) * 800
			a: Action
			start := time.tick_now()
			if i < -20 {reset_marks(&e.marks, &p)}
			arrangement(c, e, layout(c, e), &a)
			issued := time.tick_now()
			ok := s.FlushRenderer(c.renderer)
			done := time.tick_now()
			if !testing.expect(t, ok) {return}
			if i < -20 {cold[i + 20 + len(cold)] = i64(time.tick_diff(start, done))}
			if i >= 0 {
				times[i] = i64(time.tick_diff(start, done))
				submit[i] = i64(time.tick_diff(start, issued))
			}
		}
		scene := "Two visible bars" if cropped else "Repeated clips"
		percentiles(fmt.tprintf("%s · rebuild + submit + flush", scene), cold[:])
		percentiles(fmt.tprintf("%s · submit", scene), submit[:])
		percentiles(fmt.tprintf("%s · submit + flush", scene), times[:])
	}
}

@(private = "file")
arrangement_fixture :: proc(cropped: bool, alloc: mem.Allocator) -> model.Project {
	context.allocator = alloc
	n := 1 if cropped else 8
	repeats := 1 if cropped else 8
	bars := 256 if cropped else 4
	p := model.Project {
		name        = "Arrangement",
		tempo_milli = 120000,
		samples     = make([]model.Sample, 8),
		tracks      = make([]model.Track, n),
		patterns    = make([]model.Pattern, n),
		clips       = make([]model.Clip, n * repeats),
	}
	for &sample, i in p.samples {
		sample.id = fmt.aprintf("s%d", i)
		sample.name = sample.id
	}
	for &pat, i in p.patterns {
		id := fmt.aprintf("lane-%d", i)
		p.tracks[i] = {
			id   = id,
			name = id,
		}
		pat = {
			id     = id,
			name   = id,
			length = bars * model.BAR,
			notes  = make([]model.Note, bars * 128),
		}
		for &note, j in pat.notes {
			note = {
				id       = fmt.aprintf("note-%d", j),
				sample   = p.samples[j % 8].id,
				tick     = j * 30,
				key      = 48 + (j * 7) % 36 if cropped else 60,
				velocity = 96,
				duration = 24,
			}
		}
		for k in 0 ..< repeats {
			p.clips[i * repeats + k] = {
				id      = fmt.aprintf("clip-%d-%d", i, k),
				track   = id,
				pattern = id,
				tick    = k * pat.length,
			}
		}
	}
	assert(model.validate(&p) == "")
	return p
}
