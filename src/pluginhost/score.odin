package pluginhost

import clap "../claphost"
import "../files"
import "../model"
import "../wire"
import "core:encoding/json"
import "core:math"

@(private)
read_score :: proc(
	path: string,
	rate: int,
) -> (
	score: model.Clip_Score,
	events: []Event,
	frames: int,
	err: string,
) {
	data, why := files.read(path, 64 << 10)
	if why != "" {return {}, nil, 0, why}
	if !wire.safe(data) ||
	   json.unmarshal(
		   data,
		   &score,
		   .JSON,
		   flags = {.Disallow_Unknown_Fields, .Disallow_Integer_Wrap},
	   ) !=
		   nil {
		return {}, nil, 0, "malformed clip score"
	}
	if why = model.validate_score(&score); why != "" {return {}, nil, 0, why}
	first := model.frame(score.start_tick, score.tempo_milli, rate)
	frames = model.frame(score.start_tick + score.length, score.tempo_milli, rate) - first
	events = make([]Event, 2 * len(score.notes))
	for n, i in score.notes {
		start := score.start_tick + n.tick
		on := model.frame(start, score.tempo_milli, rate) - first
		off := model.frame(start + n.duration, score.tempo_milli, rate) - first
		events[2 * i] = {on, i, n.key, n.velocity}
		events[2 * i + 1] = {off, i, n.key, 0}
	}
	sort_events(events)
	return
}

@(private)
Position :: struct {
	frame:             i64,
	tempo, beat, rate: f64,
}

@(private)
score_position :: proc(score: ^model.Clip_Score, rate: int) -> Position {
	if score.version == 0 {return {tempo = 120, rate = f64(rate)}}
	return {
		tempo = f64(score.tempo_milli) / 1000,
		frame = i64(model.frame(score.start_tick, score.tempo_milli, rate)),
		beat = f64(score.start_tick) / model.PPQ,
		rate = f64(rate),
	}
}

// Derive each block's clock from its absolute position, avoiding cumulative
// rounding drift. Score positions are bounded by model.MAX_TICK and the
// bounce limit, safely within signed 64-bit CLAP fixed-point range.
@(private)
at_frame :: proc(origin: Position, offset: int) -> Position {
	pos := origin
	pos.frame += i64(offset)
	pos.beat += f64(offset) * pos.tempo / (60 * pos.rate)
	return pos
}

@(private)
clap_transport :: proc(pos: Position) -> clap.Event_Transport {
	bar := i32(pos.beat / 4)
	FACTOR :: 1 << 31
	return {
		header = {size = size_of(clap.Event_Transport), type = clap.EVENT_TRANSPORT},
		// tempo, beats and seconds timelines, time signature, playing
		flags = 1 << 0 | 1 << 1 | 1 << 2 | 1 << 3 | 1 << 4,
		song_pos_beats = i64(math.round(pos.beat * FACTOR)),
		song_pos_seconds = i64(math.round(f64(pos.frame) * FACTOR / pos.rate)),
		bar_number = bar,
		bar_start = i64(bar) * 4 * FACTOR,
		tempo = pos.tempo,
		tsig_num = 4,
		tsig_denom = 4,
	}
}
