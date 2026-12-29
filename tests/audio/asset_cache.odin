package audio_tests

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:testing"
import "core:thread"

@(private = "file")
cache_fixture :: proc(t: ^testing.T) -> (string, model.Project) {
	root, err := os.mkdir_temp("", "sig-cache-*", context.allocator)
	assert(err == nil)
	testing.expect(t, os.mkdir(fmt.aprintf("%s/assets", root)) == nil)
	testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s/assets/a.wav", root), audio.fixture()) == nil,
	)
	p := model.Project {
		tempo_milli = 120000,
		tracks      = []model.Track{{id = "t"}},
		samples     = []model.Sample{{id = "a"}, {id = "missing"}},
		patterns    = []model.Pattern {
			{
				id = "p",
				length = model.BAR,
				notes = []model.Note{{id = "n", sample = "a", key = 60, velocity = 127}},
			},
		},
		clips       = []model.Clip{{id = "c", track = "t", pattern = "p"}},
	}
	p.tracks = slice.clone(p.tracks)
	p.samples = slice.clone(p.samples)
	p.patterns = slice.clone(p.patterns)
	p.patterns[0].notes = slice.clone(p.patterns[0].notes)
	p.clips = slice.clone(p.clips)
	return root, p
}

@(test)
shared_assets_immutable_across_replacement :: proc(t: ^testing.T) {
	scratch, first, second: vm.Arena
	defer vm.arena_destroy(&scratch)
	defer vm.arena_destroy(&first)
	defer vm.arena_destroy(&second)
	context.allocator = vm.arena_allocator(&scratch)
	root, p := cache_fixture(t)
	defer os.remove_all(root)
	cache: audio.Asset_Cache
	a, b, c := audio.Asset_Lease {
			cache = &cache,
		}, audio.Asset_Lease {
			cache = &cache,
		}, audio.Asset_Lease {
			cache = &cache,
		}
	defer audio.release_assets(&a)
	defer audio.release_assets(&b)
	defer audio.release_assets(&c)
	old: ^audio.Plan
	{
		context.allocator = vm.arena_allocator(&first)
		why: string
		old, why = audio.compile(&p, root, 48000, lease = &a)
		if !testing.expect_value(t, why, "") {return}
	}
	original, ok := audio.plan_sample(old, "a")
	testing.expect(t, ok && original.frames[0].x != 0)
	bytes := len(original.frames) * size_of([2]f32)
	gen := audio.sample_generation(old, "a")
	testing.expect(t, gen > 0 && cache.bytes == bytes)
	_, busy := audio.compile(&p, root, 48000, lease = &a)
	testing.expect(t, busy != "" && a.count == 1)
	next, why := audio.compile_live(&p, root, 44100, "t", lease = &b)
	if !testing.expect_value(t, why, "") {return}
	shared, _ := audio.plan_sample(next, "a")
	testing.expect(t, raw_data(original.frames) == raw_data(shared.frames) && cache.bytes == bytes)
	testing.expect(t, audio.sample_generation(next, "a") == gen)
	audio.release_assets(&a)
	vm.arena_destroy(&first)
	testing.expect(t, shared.frames[0].x != 0 && shared.frames[len(shared.frames) - 1] == {})
	// Same file name, sample count, and rate; only the payload changes.
	dir := files.subdir(root, "assets")
	defer files.close(dir)
	raw := audio.fixture()
	raw[44], raw[45] = 0, 0
	testing.expect_value(t, files.publish_leaf(dir, "a.wav", raw, true), "")
	replaced: ^audio.Plan
	{
		context.allocator = vm.arena_allocator(&second)
		replaced, why = audio.compile(&p, root, 48000, lease = &c)
		if !testing.expect_value(t, why, "") {return}
	}
	fresh, _ := audio.plan_sample(replaced, "a")
	testing.expect(t, cache.bytes == 2 * bytes && audio.sample_generation(replaced, "a") != gen)
	testing.expect(t, shared.frames[0].x != 0 && fresh.frames[0].x == 0)
	files.remove_leaf(dir, "a.wav")
	_, missing := audio.compile(&p, root, 48000, lease = &a)
	testing.expect(t, missing != "" && fresh.frames[0].x == 0)
	audio.release_assets(&b)
	audio.release_assets(&c)
	audio.release_assets(&c)
	testing.expect(t, cache.bytes == 0 && cache.head == nil)
}

@(test)
shared_assets_failure_rollback :: proc(t: ^testing.T) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.allocator = vm.arena_allocator(&scratch)
	root, p := cache_fixture(t)
	defer os.remove_all(root)
	cache := audio.Asset_Cache {
		bytes = audio.MAX_CACHED_PCM - 1,
	}
	lease := audio.Asset_Lease {
		cache = &cache,
	}
	defer audio.release_assets(&lease)
	_, capacity := audio.compile(&p, root, 48000, lease = &lease)
	testing.expect(
		t,
		capacity != "" && lease.count == 0 && cache.bytes == audio.MAX_CACHED_PCM - 1,
	)
	cache.bytes = 0
	p.patterns[0].notes = []model.Note {
		p.patterns[0].notes[0],
		{id = "n2", sample = "missing", key = 60, velocity = 127},
	}
	_, why := audio.compile(&p, root, 48000, lease = &lease)
	testing.expect(t, why != "" && lease.count == 0 && cache.bytes == 0 && cache.head == nil)
	_, bad := audio.compile(nil, root, 48000, lease = &lease)
	testing.expect(t, bad != "")
	// Reusing a lease after a failed compile must succeed.
	_, why = audio.audition(root, "a", 60, 48000, &lease)
	testing.expect(t, why == "" && lease.count == 1)
}

@(private = "file")
Cache_Job :: struct {
	p:       ^model.Project,
	root:    string,
	lease:   audio.Asset_Lease,
	samples: [][2]f32,
}

@(private = "file")
compile_cached :: proc(job: ^Cache_Job) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	if plan, why := audio.compile(job.p, job.root, 48000, lease = &job.lease); why == "" {
		src, _ := audio.plan_sample(plan, "a")
		job.samples = src.frames
	}
}

@(test)
shared_assets_concurrent_compilers :: proc(t: ^testing.T) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.allocator = vm.arena_allocator(&scratch)
	root, p := cache_fixture(t)
	defer os.remove_all(root)
	cache: audio.Asset_Cache
	jobs: [4]Cache_Job
	workers: [4]^thread.Thread
	for &job, i in jobs {
		job = {
			p = &p,
			root = root,
			lease = {cache = &cache},
		}
		workers[i] = thread.create_and_start_with_poly_data(&job, compile_cached)
	}
	for worker in workers {
		if !testing.expect(t, worker != nil) {continue}
		thread.join(worker)
		thread.destroy(worker)
	}
	testing.expect(t, cache.bytes == (2400 + 1) * 8)
	for &job in jobs {
		testing.expect(
			t,
			len(job.samples) == 2401 && raw_data(job.samples) == raw_data(jobs[0].samples),
		)
		audio.release_assets(&job.lease)
	}
	testing.expect(t, cache.bytes == 0 && cache.head == nil)
}

// Analysis and export do not retain private PCM across serial calls.
@(test)
uncached_render_lifetime :: proc(t: ^testing.T) {
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.allocator = vm.arena_allocator(&scratch)
	root, p := cache_fixture(t)
	defer os.remove_all(root)
	before := vm.arena_total_used(&scratch)
	for _ in 0 ..< 4 {
		stats, why := audio.render(&p, root, "", 48000)
		if !testing.expect_value(t, why, "") {return}
		testing.expect(t, stats.frames == 96000 && stats.peak == 0.5)
	}
	testing.expect_value(t, vm.arena_total_used(&scratch), before)
	p.patterns[0].notes[0].sample = "missing"
	_, why := audio.render(&p, root, "", 48000)
	testing.expect(
		t,
		len(why) > len("assets/missing.wav") &&
		why[:len("assets/missing.wav")] == "assets/missing.wav",
	)
}
