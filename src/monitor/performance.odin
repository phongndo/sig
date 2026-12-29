// A parallel ring describes the resolved notes in the corresponding
// audio blocks. The producer owns the same slots, publication counter
// and lifetime as PCM. Only an armed recorder allocates a Transcript.
package monitor

import "core:sync"

MAX_PLAYED_NOTES :: 32_768
TYPING_CHANNEL :: 16

Played_Note :: struct {
	start_frame, duration_frames: u32, // relative to the first recorded PCM frame
	pitch, velocity, channel:     u8, // hardware 0..15, TYPING_CHANNEL for computer keys
	clipped_start, clipped_end:   bool,
}

Performance :: struct {
	notes:                        []Played_Note,
	gestures:                     []Played_Gesture,
	edges:                        [][2]u16, // note on/off order, present only with gestures
	expression_lost:              bool,
	start_frame, frames, latency: int, // timeline anchor, captured length, plug-in delay
}

// No addresses, slices or native pointers cross the process boundary.
@(private)
Key_State :: struct {
	pitch, velocity, channel: u8,
}

Played_Keys :: struct {
	held:   [MAX_VOICES]Key_State,
	wheels: Wheels_State,
}

@(private)
Played_Event :: struct {
	offset, id: u8,
	key:        Key_State,
}

@(private)
Played_Block :: struct {
	stamp:  u32,
	count:  u16,
	before: [MAX_VOICES]Key_State,
	wheels: Wheel_Block,
	events: [MAX_NOTES]Played_Event,
}

#assert(BLOCK <= 256 && MAX_VOICES <= 256 && MAX_NOTES <= 65535)
#assert(CAPACITY % BLOCK == 0 && (BLOCK & (BLOCK - 1)) == 0)

// Worker only, after the processor accepts the block and before p.write.
// Store the pre-block keys for a punch-in partway through this block.
publish_played :: proc "contextless" (
	p: ^Page,
	keys: ^Played_Keys,
	head: u32,
	notes: []Note,
	controls: []Gesture = nil,
) {
	b := &p.played[(head & (CAPACITY - 1)) / BLOCK]
	b.stamp, b.count, b.before = head + 1, u16(len(notes)), keys.held
	publish_gestures(&b.wheels, &keys.wheels, controls)
	for v, i in notes {
		key := Key_State{u8(v.pitch), u8(v.velocity), u8(v.channel)}
		b.events[i] = {u8(v.offset), u8(v.id), key}
		keys.held[v.id] = key if v.velocity > 0 else Key_State{}
	}
}

// Editor-private. The consumer is the only writer until it retires.
// No metadata error affects the audio or grants access outside this buffer.
Transcript :: struct {
	notes:      [MAX_PLAYED_NOTES]Played_Note,
	count:      int,
	held:       [MAX_VOICES]Key_State,
	expression: ^Expression_Take,
	active:     [TYPING_CHANNEL + 1][2]u64,
	index:      [MAX_VOICES]int,
	block:      Played_Block,
	next:       int,
	read:       u32,
	take:       Performance,
	issue:      string,
	sealed:     bool,
}

@(private)
BAD_TRANSCRIPT :: "Invalid instrument note stream"
@(private)
FULL_TRANSCRIPT :: "Instrument performance exceeds 32,768 notes"

@(private)
start_played :: proc "contextless" (t: ^Transcript, id, frame: int, clipped: bool) {
	if t.count == len(t.notes) {
		// The worker may still trim the final device tile to a shorter
		// contiguous WAV prefix. Remember the first rejected onset.
		t.take.frames, t.issue = frame, FULL_TRANSCRIPT
		return
	}
	k := t.held[id]
	t.index[id] = t.count
	if x := t.expression; x != nil {
		x.edges[t.count] = {1 if clipped else u16(3 + 2 * t.next), 0}
	}
	t.notes[t.count] = {
		start_frame   = u32(frame),
		pitch         = k.pitch,
		velocity      = k.velocity,
		channel       = k.channel,
		clipped_start = clipped,
		clipped_end   = true,
	}
	t.count += 1
}

// One voice per pitch and input source, including under sustain.
// The worker releases a previous voice before retriggering the key.
@(private)
press_played :: proc "contextless" (t: ^Transcript, key: Key_State) -> bool {
	word := &t.active[key.channel][key.pitch / 64]
	mask := u64(1) << (key.pitch % 64)
	if word^ & mask != 0 {return false}
	word^ |= mask
	return true
}

// Negative offsets reconstruct the keys before the first retained
// sample. Retrigger, pedal and voice stealing were already resolved by notes.
@(private)
apply_played :: proc "contextless" (t: ^Transcript, event: Played_Event, frame: int) -> bool {
	id := int(event.id)
	k := event.key
	if id >= MAX_VOICES ||
	   k.pitch > 127 ||
	   k.velocity > 127 ||
	   k.channel > TYPING_CHANNEL {return false}
	old := t.held[id]
	if k.velocity > 0 {
		if old.velocity != 0 || !press_played(t, k) {return false}
		t.held[id] = k
		if frame >= 0 {start_played(t, id, frame, false)}
	} else {
		if old.velocity == 0 || old.pitch != k.pitch || old.channel != k.channel {return false}
		t.active[k.channel][k.pitch / 64] &~= u64(1) << (k.pitch % 64)
		t.held[id] = {}
		if frame >= 0 {
			n := &t.notes[t.index[id]]
			n.duration_frames = u32(frame) - n.start_frame
			n.clipped_end = false
			if x := t.expression; x != nil {x.edges[t.index[id]][1] = u16(3 + 2 * t.next)}
		}
	}
	return true
}

// Consume the half-open prefix up to limit. Advancing next only after
// consumption preserves order, including a release and retrigger together.
@(private)
played_until :: proc "contextless" (t: ^Transcript, inside, limit: int) -> bool {
	b := &t.block
	for t.next < int(b.count) {
		ev := b.events[t.next]
		offset := int(ev.offset)
		if offset >= BLOCK || t.next > 0 && b.events[t.next - 1].offset > ev.offset {return false}
		if offset >= limit {break}
		if !apply_played(t, ev, t.take.frames + offset - inside) || t.issue != "" {return false}
		t.next += 1
	}
	return true
}

@(private)
open_played_block :: proc "contextless" (t: ^Transcript, p: ^Page, inside: int) -> bool {
	// Read the shared bytes once. Only validated private counts, offsets
	// and gate IDs may drive indexing in the editor.
	b := &t.block
	b^ = p.played[(t.read & (CAPACITY - 1)) / BLOCK]
	if b.stamp != t.read - u32(inside) + 1 || b.count > MAX_NOTES {return false}
	t.next = 0
	if !t.take.expression_lost && !read_gestures(t, inside) {t.take.expression_lost = true}
	if t.take.frames > 0 {return t.held == b.before}
	t.held = b.before
	for k in t.held {
		if k.velocity == 0 && k != {} ||
		   k.pitch > 127 ||
		   k.velocity > 127 ||
		   k.channel > TYPING_CHANNEL {return false}
		if k.velocity != 0 && !press_played(t, k) {return false}
	}
	if !played_until(t, inside, inside) {return false}
	for key, id in t.held {
		if key.velocity > 0 {start_played(t, id, 0, true)}
	}
	return true
}

// Work is bounded by the number of PCM blocks touched. Reuse the private
// copy until its last frame. A wrapping u32 read index is intentional.
@(private)
consume_played :: proc "contextless" (t: ^Transcript, p: ^Page, read: u32, n: int) {
	if t.issue != "" || sync.atomic_load(&t.sealed) {return}
	latency := int(sync.atomic_load(&p.latency))
	if t.take.frames == 0 {
		t.read = read
		t.take.latency = latency
	}
	if t.read != read || latency > 10 * RATE || latency != t.take.latency {
		t.issue = BAD_TRANSCRIPT
		return
	}
	left := n
	for left > 0 {
		inside := int(t.read & (BLOCK - 1))
		count := min(left, BLOCK - inside)
		if (t.take.frames == 0 || inside == 0) && !open_played_block(t, p, inside) {
			t.issue = BAD_TRANSCRIPT
			return
		}
		if !played_until(t, inside, inside + count) {
			if t.issue == "" {t.issue = BAD_TRANSCRIPT}
			return
		}
		t.read += u32(count)
		t.take.frames += count
		left -= count
	}
}

// Disk worker only, once the callback has withdrawn. The final PCM tile
// can be shorter than what the device heard due to Stop or the WAV limit.
finish_performance :: proc(t: ^Transcript, start_frame, frames: int) {
	if t == nil {return}
	if t.issue == FULL_TRANSCRIPT && frames <= t.take.frames {t.issue = ""}
	if t.issue == "" && (frames < 0 || frames > t.take.frames) {t.issue = BAD_TRANSCRIPT}
	if t.issue == "" {
		t.take.start_frame, t.take.frames = start_frame, frames
		n := 0
		for v, i in t.notes[:t.count] {
			if int(v.start_frame) >= frames {break}
			// A carried note ending exactly at punch-in never sounded here.
			if v.clipped_start && !v.clipped_end && v.duration_frames == 0 {continue}
			t.notes[n] = v
			if x := t.expression; x != nil && i != n {x.edges[n] = x.edges[i]}
			remaining := u32(frames) - v.start_frame
			if v.clipped_end || v.duration_frames >= remaining {
				t.notes[n].duration_frames, t.notes[n].clipped_end = remaining, true
			}
			n += 1
		}
		t.take.notes = t.notes[:n]
		finish_gestures(t)
	}
	sync.atomic_store(&t.sealed, true)
}

// Borrowed read-only until the recording owner closes. No mapping is needed.
performance :: proc(t: ^Transcript) -> (Performance, string) {
	if t == nil {return {}, "No instrument transcript"}
	if !sync.atomic_load(&t.sealed) {return {}, "Instrument capture is still active"}
	if t.issue != "" {return {}, t.issue}
	return t.take, ""
}
