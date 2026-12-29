package audio

import "../files"
import "../model"
import "base:runtime"
import "core:sync"

// One stable cache per editor. It owns only decoded PCM still leased by
// snapshots, plus reservations for any concurrent decodes. Zero is ready.
// No callback ever operates on the cache or changes a reference count.
MAX_CACHED_PCM :: 1 << 30
Asset_Cache :: struct {
	proofs:     Proof_Cache,
	mutex:      sync.Mutex,
	head:       ^Cached_PCM,
	bytes:      int,
	generation: u64,
}

// Bind to a cache before compile. Keep the lease until the last reader of
// its plan has retired. Releasing it preserves the cache binding for reuse.
Asset_Lease :: struct {
	cache: ^Asset_Cache,
	items: [model.MAX_ITEMS + model.MAX_FREEZES + model.MAX_PRINTS]^Cached_PCM,
	count: int,
}

// A normal sample or another content-addressed name may be a hard link
// to this file. Only reuse frozen PCM verified against this exact digest.
@(private)
Wave_Key :: struct {
	stamp:  files.Reader_Stamp,
	frozen: bool,
	digest: [32]byte,
}

@(private)
Cached_PCM :: struct {
	next:        ^Cached_PCM,
	key:         Wave_Key,
	sample:      Sample,
	refs, bytes: int,
	generation:  u64,
}

release_assets :: proc(lease: ^Asset_Lease) {
	if lease == nil || lease.count == 0 {return}
	cache := lease.cache
	sync.mutex_lock(&cache.mutex)
	defer sync.mutex_unlock(&cache.mutex)
	heap := runtime.heap_allocator()
	for &entry in lease.items[:lease.count] {
		entry.refs -= 1
		if entry.refs == 0 {
			link := &cache.head
			for link^ != entry {link = &link^.next}
			link^ = entry.next
			cache.bytes -= entry.bytes
			delete(entry.sample.frames, heap)
			free(entry, heap)
		}
		entry = nil
	}
	lease.count = 0
}

@(private)
cached_entry :: proc(cache: ^Asset_Cache, key: Wave_Key) -> ^Cached_PCM {
	if !files.reusable_stamp(key.stamp) {return nil}
	for entry := cache.head; entry != nil; entry = entry.next {
		if entry.key == key {return entry}
	}
	return nil
}

@(private)
lease_entry :: proc(lease: ^Asset_Lease, entry: ^Cached_PCM, generation: ^u64) -> Sample {
	entry.refs += 1
	lease.items[lease.count] = entry
	lease.count += 1
	if generation != nil {generation^ = entry.generation}
	return entry.sample
}

// Authorization and identity checks happen on the newly opened descriptor
// even on a hit. Reusing a source never exempts it from the plan budget.
@(private)
cache_lookup :: proc(
	lease: ^Asset_Lease,
	key: Wave_Key,
	size: int,
	budget: ^int,
	generation: ^u64,
) -> (
	Sample,
	string,
) {
	if lease.count >= len(lease.items) {return {}, "too many cached assets"}
	cache := lease.cache
	sync.mutex_lock(&cache.mutex)
	defer sync.mutex_unlock(&cache.mutex)
	if hit := cached_entry(cache, key); hit != nil {
		charge := max(size, hit.bytes)
		if charge > budget^ {return {}, WAVE_BUDGET_ERROR}
		budget^ -= charge
		return lease_entry(lease, hit, generation), ""
	}
	return {}, ""
}

@(private)
cache_decode :: proc(
	lease: ^Asset_Lease,
	r: ^files.Reader,
	key: Wave_Key,
	pcm: PCM,
	offset: int,
	generation: ^u64,
) -> (
	Sample,
	string,
) {
	cache := lease.cache
	bytes := (pcm.frames + 1) * size_of([2]f32)
	{
		sync.mutex_lock(&cache.mutex)
		defer sync.mutex_unlock(&cache.mutex)
		if hit := cached_entry(cache, key);
		   hit != nil {return lease_entry(lease, hit, generation), ""}
		if bytes > MAX_CACHED_PCM - cache.bytes {return {}, "active sample memory exceeds 1 GiB"}
		cache.bytes += bytes
	}
	// Avoid holding the lock over any allocation, I/O or decoding. A monitor
	// worker may compile a new plan at the same time as the editor.
	context.allocator = runtime.heap_allocator()
	sample, err := decode_reader(r, pcm, offset, key)
	after, ok := files.reader_stamp(r)
	entry, alloc_err := new(Cached_PCM)
	sync.mutex_lock(&cache.mutex)
	defer sync.mutex_unlock(&cache.mutex)
	keep := false
	defer if !keep {
		cache.bytes -= bytes
		delete(sample.frames)
		free(entry)
	}
	if err != "" {return {}, err}
	if alloc_err != nil {return {}, "cannot allocate asset cache entry"}
	if !ok || after != key.stamp {return {}, "WAV changed during read"}
	if hit := cached_entry(cache, key); hit != nil {return lease_entry(lease, hit, generation), ""}
	cache.generation += 1
	entry^ = {
		next       = cache.head,
		key        = key,
		sample     = sample,
		bytes      = bytes,
		generation = cache.generation,
	}
	cache.head = entry
	keep = true
	return lease_entry(lease, entry, generation), ""
}
