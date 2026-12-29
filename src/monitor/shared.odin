// One private, ephemeral, pointer-free mapping per explicit audition or armed instrument.
// A dedicated window worker reuses the private transport while inactive.
// Native modules only load in child processes.
package monitor

import "core:crypto"
import "core:fmt"
import "core:sync"

RATE :: 48000
BLOCK :: 128
CAPACITY :: 8192
MAX_BURST :: CAPACITY / 2
MAX_TEMPOS :: 4096
MAX_METERS :: 4096
#assert(MAX_TEMPOS + MAX_METERS == CAPACITY)
MAX_PARAMS :: 512
MAX_CHANGES :: 64
MAX_VOICES :: 64
EVENTS :: 128

// Version + layout size reject a stale CLI from another build.
@(private)
SIGNATURE :: u64(0x5349474d_0000000a)
@(private)
PREFIX :: "sig-p-"

Control :: struct {
	id:    u32,
	value: f64,
}

Commands :: struct {
	messages:    [EVENTS]struct {
		msg, stamp_ms, epoch: u32,
	},
	write, read: u32,
}

Phase :: enum u32 {
	Opening,
	Playing,
	Failed,
	Stopped,
	Captured,
}

// The application must acknowledge a separate window worker before the
// child initializes video or opens a module. Live streams leave this None.
Window_Mode :: enum u32 {
	None,
	Requested,
	Attached,
	Authorized,
	Shown,
}

Page :: struct {
	window:                      Window_Mode,
	signature:                   u64,
	size:                        int,
	lead, tempo_milli:           int,
	meter:                       [2]int,
	tempo_count, meter_count:    int,
	anchor:                      Anchor,
	initial_count:               int,
	initial:                     [MAX_PARAMS]Control,

	// A finite post-master audition has no note input or capture slot.
	// The worker sets total once before Playing. UI owns wet (0..1000).
	audition:                    bool,
	total, wet:                  u32,

	// The editor publishes this one-shot request with the stop flag. The
	// instrument reads it only after leaving the block loop. No user paths.
	capture:                     bool,
	final_count:                 int,
	final:                       [MAX_PARAMS]Control,

	// Published by the child and observed by the supervisor and UI.
	phase:                       Phase,
	error:                       [256]byte,
	latency:                     u32,
	progress:                    u32,
	// UI and physical MIDI are independent producers.
	keyboard, midi:              Commands,
	note_epoch:                  u32,
	controls:                    [MAX_PARAMS]Control,
	control_write, control_read: u32,
	stop:                        bool,
	heart:                       u32,

	// Child -> callback stereo ring. Counters wrap modulo 2^32. Only
	// producer and consumer may write their own counter.
	// During startup the unpublished ring carries the two song maps.
	// Each tick pairs with milli-BPM or (numerator << 16 | denominator).
	// The worker copies these once before loading the native module.
	// PCM owns the storage thereafter. Only written samples ever become
	// readable via write, even during initial priming.
	using ring:                  struct #raw_union {
		using maps: struct {
			tempos: [MAX_TEMPOS][2]u32,
			meters: [MAX_METERS][2]u32,
		},
		samples:    [CAPACITY][2]f32,
	},
	played:                      [CAPACITY / BLOCK]Played_Block,
	write, read:                 u32,
	underruns, dropped:          u32,
	held:                        u32,
}

// Private build diagnostic. Report the same signature and size attach checks.
worker_abi :: proc() -> string {
	return fmt.tprintf("%016x %d", SIGNATURE, size_of(Page))
}

Mapping :: struct {
	name:  [32]byte,
	page:  ^Page,
	owner: bool,
	lease: Name_Lease, // Local to the creating process, never in the shared page.
}

name :: proc(m: ^Mapping) -> string {return string(m.name[:len(PREFIX) + 24])}

// One device period may need several complete 48 kHz engine blocks.
// All three inputs come from u32 device fields, with at most a 1,024
// frame application block. Return the full demand even when it exceeds
// the live capacity so callers can reject it before loading a plug-in.
output_burst :: proc(block, period, rate: int) -> int {
	if block <= 0 || period <= 0 || rate <= 0 {return max(block, period)}
	duration := i64(period) * RATE
	unit := i64(rate) * i64(block)
	return int((duration + unit - 1) / unit) * block
}

create :: proc(
	frames, tempo: int,
	initial: []Control,
	audition := false,
	meter := [2]int{4, 4},
	tempos: [][2]u32 = nil,
	meters: [][2]u32 = nil,
) -> (
	m: Mapping,
	ok: bool,
) {
	if audition && (len(tempos) != 0 || len(meters) != 0) ||
	   len(meters) > MAX_METERS ||
	   len(tempos) > MAX_TEMPOS ||
	   len(initial) > MAX_PARAMS ||
	   tempo < 20_000 ||
	   tempo > 400_000 {return}
	raw: [12]byte
	crypto.rand_bytes(raw[:])
	digits := "0123456789abcdef"
	copy(m.name[:], PREFIX)
	for b, i in raw {
		m.name[len(PREFIX) + i * 2] = digits[b >> 4]
		m.name[len(PREFIX) + i * 2 + 1] = digits[b & 15]
	}
	m.owner = true
	p := map_page(&m)
	if p == nil {return}
	m.page = p
	p^ = {}
	p.size = size_of(Page)
	p.tempo_milli = tempo
	p.tempo_count = copy(p.tempos[:], tempos)
	p.meter_count = copy(p.meters[:], meters)
	p.meter = meter
	p.audition = audition
	p.wet = 1000
	p.lead = clamp(frames, BLOCK, MAX_BURST) + BLOCK
	p.initial_count = copy(p.initial[:], initial)
	sync.atomic_store(&p.signature, SIGNATURE)
	ok = true
	return
}

attach :: proc(token: string, audition := false) -> (m: Mapping, ok: bool) {
	if len(token) != len(PREFIX) + 24 || token[:len(PREFIX)] != PREFIX {return}
	for c in transmute([]byte)token[len(PREFIX):] {
		if !(c >= '0' && c <= '9' || c >= 'a' && c <= 'f') {return}
	}
	copy(m.name[:], token)
	p := map_page(&m)
	if p == nil {return}
	m.page = p
	if sync.atomic_load(&p.signature) != SIGNATURE ||
	   p.size != size_of(Page) ||
	   p.audition != audition ||
	   p.initial_count < 0 ||
	   p.initial_count > MAX_PARAMS ||
	   p.lead < BLOCK ||
	   p.lead > CAPACITY - BLOCK ||
	   p.tempo_count < 0 ||
	   p.tempo_count > MAX_TEMPOS ||
	   p.meter_count < 0 ||
	   p.meter_count > MAX_METERS ||
	   (audition || sync.atomic_load(&p.window) != .None) &&
		   (p.tempo_count != 0 || p.meter_count != 0) ||
	   p.tempo_milli < 20_000 ||
	   p.tempo_milli > 400_000 {
		close(&m)
		return
	}
	ok = true
	return
}

close :: proc(m: ^Mapping) {
	if m.page != nil {unmap_page(m)}
	m^ = {}
}

// Hide the name as soon as the child confirms attachment. Each process
// keeps its own view until the last reader in that process has finished.
unlink :: proc(m: ^Mapping) {
	if m.owner && m.page != nil && unlink_name(m) {m.owner = false}
}

fail :: proc(p: ^Page, message: string) {
	copy(p.error[:len(p.error) - 1], message)
	sync.atomic_store(&p.phase, .Failed)
}

send_control :: proc(p: ^Page, control: Control) -> bool {
	w := sync.atomic_load(&p.control_write)
	if w - sync.atomic_load(&p.control_read) >= MAX_PARAMS {return false}
	p.controls[w & (MAX_PARAMS - 1)] = control
	sync.atomic_store(&p.control_write, w + 1)
	return true
}

drain_controls :: proc(p: ^Page, dest: ^[MAX_CHANGES]Control) -> int {
	r := sync.atomic_load(&p.control_read)
	n := min(sync.atomic_load(&p.control_write) - r, MAX_CHANGES)
	count := 0
	for i in 0 ..< n {
		v := p.controls[(r + i) & (MAX_PARAMS - 1)]
		index := count
		for old, j in dest[:count] {
			if old.id == v.id {index = j; break}
		}
		dest[index] = v
		if count == index {count += 1}
	}
	if n > 0 {sync.atomic_store(&p.control_read, r + n)}
	return count
}
