// Compare rotating edit snapshots with and without a shared asset cache.
// Synthetic stereo impulses only. Each invocation measures one workload.
package main

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:time"

RATE :: 48000
REPEATS :: 31

source :: proc(dir: files.Directory, id: string, seconds, index: int) {
	file, start_err := files.begin(fmt.aprintf("%s.wav", id), dir)
	assert(start_err == "")
	defer files.discard(&file)
	header := audio.header(RATE, 2, RATE * seconds)
	assert(files.write(&file, header[:]))
	block: [4 * RATE]byte
	block[1] = byte(index + 1)
	block[len(block) - 1] = 0xff
	for _ in 0 ..< seconds {assert(files.write(&file, block[:]))}
	assert(files.commit(&file) == "")
}

main :: proc() {
	seconds, count, shared := 600, 3, true
	if len(os.args) > 1 {
		switch os.args[1] {
		case "five":
			seconds, count = 300, 1
		case "uncached":
			seconds, count, shared = 300, 1, false
		case "ten":
			count = 1
		case:
			panic("expected five, uncached, ten or no argument for three tracks")
		}
	}
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.allocator = vm.arena_allocator(&scratch)
	root, err := os.mkdir_temp("build", "sig-recording-*", context.allocator)
	assert(err == nil)
	defer os.remove_all(root)
	assert(os.mkdir(fmt.aprintf("%s/assets", root)) == nil)
	dir := files.subdir(root, "assets")
	defer files.close(dir)
	src := [3]string{"a", "b", "c"}
	tracks: [3]model.Track
	samples: [3]model.Sample
	patterns: [3]model.Pattern
	clips: [3]model.Clip
	notes: [3]model.Note
	for name, i in src[:count] {
		source(dir, name, seconds, i)
		tracks[i] = {
			id   = name,
			name = name,
		}
		samples[i] = {
			id   = name,
			name = name,
		}
		notes[i] = {
			id       = name,
			sample   = name,
			key      = 60,
			velocity = 127,
		}
		patterns[i] = {
			id     = name,
			name   = name,
			length = (seconds / 2) * model.BAR,
			notes  = notes[i:i + 1],
		}
		clips[i] = {
			id      = name,
			pattern = name,
			track   = name,
		}
	}
	p := model.Project {
		tempo_milli = 120000,
		tracks      = tracks[:count],
		samples     = samples[:count],
		patterns    = patterns[:count],
		clips       = clips[:count],
	}
	arenas: [3]vm.Arena
	cache: audio.Asset_Cache
	leases: [3]audio.Asset_Lease
	if shared {for &l in leases {l.cache = &cache}}
	times: [REPEATS + 1]time.Duration
	for &dt, i in times {
		a := &arenas[i % 3]
		lease := &leases[i % 3] if shared else nil
		start := time.tick_now()
		audio.release_assets(lease)
		vm.arena_free_all(a)
		context.allocator = vm.arena_allocator(a)
		tracks[0].gain_db = -f64(i)
		plan, why := audio.compile(&p, root, RATE, lease = lease)
		dt = time.tick_diff(start, time.tick_now())
		assert(why == "", why)
		assert(plan.length == seconds * RATE)
		for id, j in src[:count] {
			s, ok := audio.plan_sample(plan, id)
			assert(
				ok &&
				s.frames[0].x == f32(j + 1) / 128 &&
				s.frames[seconds * RATE - 1].y == -1.0 / 128,
			)
		}
	}
	slice.sort(times[1:])
	fmt.printf(
		"%dx%ds shared=%v first=%v median=%v p95=%v PCM=%d bytes\n",
		count,
		seconds,
		shared,
		times[0],
		times[1 + REPEATS / 2],
		times[(95 * REPEATS - 1) / 100 + 1],
		cache.bytes,
	)
	for &l in leases {audio.release_assets(&l)}
	assert(cache.bytes == 0 && cache.head == nil)
	for &a in arenas {vm.arena_destroy(&a)}
}
