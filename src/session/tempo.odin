package session

import "../model"
import "core:slice"

// A draft borrows the immutable index until its first clock edit. Reuse
// a single working slice for every tempo command in the transaction.
// Clip trims and splits later in this batch must see the updated clock.
@(private)
change_tempo :: proc(d: ^Draft, tick, tempo_milli: int, remove: bool) -> string {
	if tick < 0 || tick >= model.MAX_TICK || (remove && tick == 0) {
		return "tempo changes need tick 1..999999999"
	}
	if !remove && (tempo_milli < 20000 || tempo_milli > 400000) {
		return "tempo must be 20000..400000 milli-BPM"
	}
	if len(d.tempo.points) > 0 && cap(d.tempo_edit) == 0 {
		d.tempo_edit = slice.clone_to_dynamic(d.tempo.points)
	}
	if tick == 0 {
		d.tempo.base_milli = tempo_milli
	} else {
		i := model.tempo_index(d.tempo, tick)
		found := i >= 0 && d.tempo.points[i].tick == tick
		if remove {
			if !found {return "no tempo change at this tick"}
			ordered_remove(&d.tempo_edit, i)
		} else if found {
			d.tempo_edit[i].tempo_milli = tempo_milli
		} else {
			if len(d.tempo_edit) >= model.MAX_TEMPO_POINTS {return "too many tempo changes"}
			inject_at(
				&d.tempo_edit,
				i + 1,
				model.Tempo_Point{tick = tick, tempo_milli = tempo_milli},
			)
		}
	}
	return reindex_tempo(d)
}

@(private)
reindex_tempo :: proc(d: ^Draft) -> string {
	d.tempo.points = d.tempo_edit[:]
	if !model.index_tempos(d.tempo) {return "invalid tempo map"}

	// Origin tick and source samples stay fixed. The visible left edge of
	// a trim can therefore move to a different musical tick.
	if len(d.audio) != 0 {
		for &clip in d.clips {
			if a, ok := d.audio[clip.id]; ok {
				clip.tick = model.tick_at_source(a, d.tempo, a.start_frame)
			}
		}
	}
	return ""
}
