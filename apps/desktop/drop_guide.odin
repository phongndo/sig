package main

import "../../src/model"
import "core:fmt"
import "core:math"
import "core:strings"

DROP_ALT :: "Option" when ODIN_OS == .Darwin else "Alt"

File_Target :: struct {
	valid, snapped, layer, stale: bool,
	x, y, tick, row:              int,
	track:                        Mixer_Id,
}

// DropEvent uses window coordinates, independent of internal mouse motion.
// Resolve exactly the same projected lanes and partial edges as arrangement().
file_target :: proc(e: ^Editor, x, y: int, snap: bool, layer := false) -> File_Target {
	g := &e.space.geometry
	if !g.visible[.Arrangement] {return {}}
	b := g.panel_rects[.Arrangement]
	width := b.w - GUTTER - PAD
	if width <= 0 ||
	   x < b.x + GUTTER ||
	   x >= b.x + b.w - PAD ||
	   y < b.y + TABS ||
	   y >= b.y + b.h {return {}}
	view := timeline_window(e)
	raw := time_at(view, x - b.x - GUTTER, width)
	t := File_Target {
		valid = true,
		x     = x,
		y     = y,
		layer = layer,
		tick  = clamp(int(raw + 0.5), 0, model.MAX_TICK),
	}
	if step := clip_grid(e); snap && step > 1 {
		// Keep the guide on screen, allowing a downbeat on the right edge.
		first := int(math.ceil(view.first / f64(step)))
		last := min(int(view.first + view.span), model.MAX_TICK) / step
		if first <= last {
			t.tick = clamp(int(raw / f64(step) + 0.5), first, last) * step
			t.snapped = true
		}
	}
	if !layer || e.current == nil || e.current.project == nil {return t}
	l := arrangement_layout(e, b.h + HEADER)
	local := y - b.y + HEADER
	if local >= LANES && local < l.split {
		tracks := e.current.project.tracks
		axis := track_rows(e, l)
		stop_row_axis(e, axis)
		rows := row_window(axis, LANES, len(tracks))
		if rows.end > rows.first && local < row_y(rows, rows.end) {
			t.row = row_at(rows, local)
			t.track = mix_id(tracks[t.row].id)
		}
	}
	// A refresh, resize or external edit can move a different track under
	// a stationary pointer. Require a fresh vertical choice in that case.
	old := &e.file_target
	if old.layer && old.y == y && (old.stale || old.track != t.track) {
		t.track, t.stale = {}, true
	}
	return t
}

// Modifiers may change during an external drag without another position event.
update_file_guide :: proc(e: ^Editor, snap, layer: bool) -> bool {
	old := e.file_target
	if !old.valid {return false}
	if record_busy(e) {e.file_target = {}} else {
		e.file_target = file_target(e, old.x, old.y, snap, layer)
	}
	return old != e.file_target
}

// SDL provides the file path only on release. Describe both possibilities.
drop_hint :: proc(e: ^Editor) -> string {
	t := &e.file_target
	grid := ""
	if t.snapped {grid = "    ·    Release Shift for free placement"} else if clip_grid(e) > 1 {
		grid = "    ·    Shift to snap"
	}
	if !t.layer {return fmt.tprintf("New tracks    ·    " + DROP_ALT + " to layer audio or mute MIDI%s", grid)}
	if t.stale {return "Track changed    ·    Move to choose a track again    ·    MIDI clips muted"}
	if t.track.n ==
	   0 {return "Point at a track for audio    ·    Release " + DROP_ALT + " for new tracks    ·    MIDI clips muted"}
	return fmt.tprintf(
		"Layer audio on %s    ·    MIDI clips muted%s",
		e.current.project.tracks[t.row].name,
		grid,
	)
}

drop_on_timeline :: proc(
	e: ^Editor,
	path: string,
	x, y: int,
	snap := false,
	layer := false,
) -> bool {
	target := file_target(e, x, y, snap, layer)
	if !target.valid {return false}
	lower := strings.to_lower(path, context.temp_allocator)
	if midi_path(lower) {
		import_score(e, path, target.tick, muted = layer)
		return true
	}
	if !strings.has_suffix(lower, ".wav") &&
	   !strings.has_suffix(lower, ".mp3") &&
	   !strings.has_suffix(lower, ".flac") {return false}
	if layer && target.track.n == 0 {
		notice(e, "Choose a track for audio or release " + DROP_ALT + " to add a new track", true)
		return true
	}
	import_audio(e, path, target.tick, target.track)
	return true
}
