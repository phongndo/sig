package monitor

import "core:sync"

// Project frames, distinct from both the continuous processor frame and
// the wrapping audio ring index. end is a loop boundary or one-shot EOF.
Motion :: struct {
	frame, start, end: int,
	playing, loop:     bool,
}

@(private)
Anchor :: struct {
	serial: u64,
	read:   u32,
	song:   Motion,
}

// A single writer. The UI seeds the opening worker until it connects
// the live input. Only the audio callback writes after that handoff.
// Every field is atomic. An overlapping read can retry on the worker.
publish_motion :: proc "contextless" (p: ^Page, read: u32, song: Motion) {
	a := &p.anchor
	sync.atomic_add(&a.serial, 1)
	sync.atomic_store(&a.read, read)
	sync.atomic_store(&a.song.frame, song.frame)
	sync.atomic_store(&a.song.start, song.start)
	sync.atomic_store(&a.song.end, song.end)
	sync.atomic_store(&a.song.playing, song.playing)
	sync.atomic_store(&a.song.loop, song.loop)
	sync.atomic_add(&a.serial, 1)
}

// Project the audible clock across the frames already queued. Keep the
// cursor parked while monitoring a paused song, including a count-in.
advance :: proc "contextless" (s: Motion, frames: int) -> Motion {
	m := s
	if !m.playing {return m}
	if m.loop && m.end > m.start {
		if m.frame < m.start || m.frame >= m.end {m.frame = m.start}
		m.frame += frames
		if m.frame >= m.end {m.frame = m.start + (m.frame - m.start) % (m.end - m.start)}
	} else {
		m.frame = min(m.frame + frames, m.end)
		m.playing = m.frame < m.end
	}
	return m
}

// A separate clock stamp handles a partial or starved read: the song
// advances by the whole device tile even when no ring samples were read.
motion_at :: proc(p: ^Page, head: u32) -> (Motion, bool) {
	a := &p.anchor
	for _ in 0 ..< 4 {
		before := sync.atomic_load(&a.serial)
		if before == 0 {return {}, true} 	// No arrangement connected.
		if before & 1 != 0 {continue}
		distance := head - sync.atomic_load(&a.read)
		song := Motion {
			frame   = sync.atomic_load(&a.song.frame),
			start   = sync.atomic_load(&a.song.start),
			end     = sync.atomic_load(&a.song.end),
			playing = sync.atomic_load(&a.song.playing),
			loop    = sync.atomic_load(&a.song.loop),
		}
		if sync.atomic_load(&a.serial) != before {continue}
		if distance > CAPACITY ||
		   song.frame < 0 ||
		   song.frame > 1 << 40 ||
		   song.start < 0 ||
		   song.end < 0 ||
		   song.end > 1 << 40 ||
		   song.loop && song.start >= song.end {break}
		return advance(song, int(distance)), true
	}
	return {}, false
}
