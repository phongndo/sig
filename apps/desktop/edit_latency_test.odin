package main

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import "core:encoding/json"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:sync"
import "core:testing"
import "core:time"
import s "vendor:sdl3"

@(private = "file")
depth_fixture :: proc(e: ^Editor) {
	assert(request(e, "new", `{"name":"Bench"}`) && refresh(e, true))
	assert(
		os.write_entire_file(fmt.aprintf("%s/assets/pulse.wav", e.root), audio.fixture()) == nil,
	)
	// Exact original fixture from benchmarks/main.odin. Publish it as the
	// initial state so the first user edit starts with an empty undo stack.
	disk := e.current.validated.disk
	notes := make([]model.Note, 10000)
	for &n, i in notes {n = {fmt.aprintf("n%d", i), "pulse", (i / 16) * 96, 60, 80, 0, ""}}
	disk.project.tracks = []model.Track{{id = "main", name = "Main", gain_db = -24}}
	disk.project.patterns = []model.Pattern{{"lane", "Lane", len(notes) * 6, notes, nil}}
	disk.project.clips = []model.Clip{{"clip", "main", "lane", 0, false}}
	disk.project.samples = []model.Sample{{id = "pulse", name = "Pulse"}}
	bytes, err := json.marshal(disk)
	assert(err == nil)
	assert(files.publish(e.manifest, bytes, true) == "" && refresh(e, true))
}

@(test)
editor_publication :: proc(t: ^testing.T) {
	if !#config(SIG_EDIT_BENCH, false) {return}
	arena, temp: vm.Arena
	defer vm.arena_destroy(&arena)
	defer vm.arena_destroy(&temp)
	context.allocator = vm.arena_allocator(&arena)
	context.temp_allocator = vm.arena_allocator(&temp)
	dir, err := os.mkdir_temp("", "sig-latency-*", context.allocator)
	assert(err == nil)
	defer os.remove_all(dir)
	assert(s.Init({.EVENTS}))
	defer s.Quit()
	e := new(Editor)
	e.root = fmt.aprintf("%s/song.sigproj", dir)
	e.manifest = fmt.aprintf("%s/project.json", e.root)
	e.view = .Roll
	defer close_editor(e)
	c: Canvas
	depth_fixture(e)
	for depth in ([3]int{0, 8, 16}) {
		for e.current.revision < depth {
			press(&c, e, {op = .NoteLevel, row = 0, delta = 70 + e.current.revision}, false)
			release(e)
			assert(!e.error)
		}
		source, why := files.read(e.manifest, 16 << 20)
		assert(why == "")
		for async in ([2]bool{false, true}) {
			N :: 31
			totals, submit, polls: [N]i64
			for i in -2 ..< N {
				vm.arena_free_all(&temp)
				assert(e.current.undo_depth == depth && e.current.revision == depth)
				e.writes.enabled = async
				start := time.tick_now()
				press(&c, e, {op = .NoteLevel, row = 0, delta = 96}, false)
				release(e)
				posted := time.tick_now()
				peak: i64
				for edit_busy(e) {
					t0 := time.tick_now()
					edit_poll(e)
					peak = max(peak, i64(time.tick_since(t0)))
					if edit_busy(e) {event: s.Event; _ = s.WaitEventTimeout(&event, 1)}
				}
				done := time.tick_now()
				e.writes.enabled = false
				if i >= 0 {
					polls[i] = peak
					totals[i] = i64(time.tick_diff(start, done))
					submit[i] = i64(time.tick_diff(start, posted))
				}
				assert(
					!e.error &&
					e.current.revision == depth + 1 &&
					sync.atomic_load(&e.rt.pending) == e.current,
				)
				assert(e.current.undo_depth == min(16, depth + 1))
				assert(e.current.plan != nil && e.current.plan.voices == 16)
				assert(
					e.grid.pattern.notes[0].velocity == 96 && len(e.grid.pattern.notes) == 10000,
				)
				assert(files.publish(e.manifest, source, true) == "" && refresh(e, true))
			}
			slice.sort(totals[:])
			slice.sort(submit[:])
			slice.sort(polls[:])
			fmt.printf(
				"worker=%v depth=%d bytes=%d n=%d median/p95/max (ns) click→publish %d/%d/%d submit %d/%d/%d poll %d/%d/%d\n",
				async,
				depth,
				len(source),
				N,
				totals[N / 2],
				totals[(N * 95 - 1) / 100],
				totals[N - 1],
				submit[N / 2],
				submit[(N * 95 - 1) / 100],
				submit[N - 1],
				polls[N / 2],
				polls[(N * 95 - 1) / 100],
				polls[N - 1],
			)
		}
	}
}
