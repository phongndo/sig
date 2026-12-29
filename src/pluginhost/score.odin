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
	data, why := files.read(path, model.MAX_SCORE_BYTES)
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
	tempo := model.Clock{score.tempo_milli, score.tempo_points}
	if !model.index_tempos(tempo) {return {}, nil, 0, "invalid score tempo map"}
	if !model.index_meters(
		{score.meter, score.meter_points},
	) {return {}, nil, 0, "invalid score meter map"}
	if why = model.validate_score(&score); why != "" {return {}, nil, 0, why}
	first := model.frame(score.start_tick, tempo, rate)
	frames = model.frame(score.start_tick + score.length, tempo, rate) - first
	events = make([]Event, 2 * len(score.notes))
	for n, i in score.notes {
		start := score.start_tick + n.tick
		on := model.frame(start, tempo, rate) - first
		off := model.frame(start + n.duration, tempo, rate) - first
		events[2 * i] = {
			offset   = on,
			note_id  = i,
			key      = n.key,
			velocity = n.velocity,
		}
		events[2 * i + 1] = {
			offset  = off,
			note_id = i,
			key     = n.key,
		}
	}
	err = sort_events(events)
	return
}

@(private)
Position :: struct {
	frame, continuous:       i64,
	paused, scheduled:       bool,
	cycle:                   [2]int,
	tempo, beat, rate:       f64,
	meter:                   model.Meter,
	start_tick, tempo_milli: int,
	timeline:                model.Clock,
	grid:                    model.Meter_Map,
	bar_number:              int, // zero-based
	bar_start:               f64, // quarters from project zero
}

@(private)
score_position :: proc(score: ^model.Clip_Score, rate: int) -> Position {
	if score.version == 0 {return {tempo = 120, rate = f64(rate)}}
	tempo := model.Clock{score.tempo_milli, score.tempo_points}
	return {
		tempo = f64(score.tempo_milli) / 1000,
		meter = score.meter,
		start_tick = score.start_tick,
		tempo_milli = score.tempo_milli,
		timeline = tempo,
		grid = {score.meter, score.meter_points},
		frame = i64(model.frame(score.start_tick, tempo, rate)),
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
	pos.continuous = pos.frame
	pos.meter = model.resolved_meter(origin.meter)
	if len(origin.timeline.points) > 0 || len(origin.grid.points) > 0 {
		tick: int
		pos.beat, pos.tempo, tick = mapped_time(origin.timeline, int(pos.frame), int(pos.rate))
		if len(origin.grid.points) > 0 {
			bar := model.bar_at(origin.grid, tick)
			pos.meter, pos.bar_number = bar.meter, bar.number - 1
			pos.bar_start = f64(bar.start) / model.PPQ
			if tick == model.MAX_TICK {
				// Tails can ring past the last editable tick.
				width := f64(model.bar_ticks(bar.meter)) / model.PPQ
				extra := int((pos.beat - pos.bar_start) / width)
				pos.bar_number += extra
				pos.bar_start += f64(extra) * width
			}
		}
	} else if origin.tempo_milli == 0 {
		pos.beat += f64(offset) * pos.tempo / (60 * pos.rate)
	} else {
		// Sum the fractional start and the elapsed quarters before
		// rounding. An exact downbeat must land in the new bar, even
		// when both terms on their own have inexact binary expansions.
		scale := 60_000 * int(pos.rate)
		frac := origin.start_tick % model.PPQ * scale + offset * origin.tempo_milli * model.PPQ
		pos.beat = f64(origin.start_tick / model.PPQ) + f64(frac) / f64(model.PPQ * scale)
	}
	return pos
}

@(private)
clap_transport :: proc(pos: Position) -> clap.Event_Transport {
	FACTOR :: 1 << 31
	quarters := i64(math.round(pos.beat * FACTOR))
	bar_length := i64(pos.meter.numerator) * 4 * FACTOR / i64(pos.meter.denominator)
	bar := quarters / bar_length
	start := bar * bar_length
	if len(pos.grid.points) > 0 {
		bar, start = i64(pos.bar_number), i64(math.round(pos.bar_start * FACTOR))
	}
	clock := clap.Event_Transport {
		header = {size = size_of(clap.Event_Transport), type = clap.EVENT_TRANSPORT},
		// tempo, beats and seconds timelines, time signature, playing
		flags = 1 << 0 | 1 << 1 | 1 << 2 | 1 << 3 | 1 << 4,
		song_pos_beats = quarters,
		song_pos_seconds = i64(math.round(f64(pos.frame) * FACTOR / pos.rate)),
		bar_number = i32(bar),
		bar_start = start,
		tempo = pos.tempo,
		tsig_num = u16(pos.meter.numerator),
		tsig_denom = u16(pos.meter.denominator),
	}
	if pos.paused {clock.flags &~= 1 << 4}
	if pos.cycle[1] > pos.cycle[0] {
		clock.flags |= 1 << 6
		clock.loop_start_beats = i64(math.round(beat_at(pos, pos.cycle[0]) * FACTOR))
		clock.loop_end_beats = i64(math.round(beat_at(pos, pos.cycle[1]) * FACTOR))
		clock.loop_start_seconds = i64(math.round(f64(pos.cycle[0]) * FACTOR / pos.rate))
		clock.loop_end_seconds = i64(math.round(f64(pos.cycle[1]) * FACTOR / pos.rate))
	}
	return clock
}

@(private)
beat_at :: proc(pos: Position, frame: int) -> f64 {
	if len(pos.timeline.points) > 0 || len(pos.grid.points) > 0 {
		beat, _, _ := mapped_time(pos.timeline, frame, int(pos.rate))
		return beat
	}
	// The project tempo is integral in milli-BPM. Form one ratio so
	// exact bar lines survive fractional tempos such as 66.1 BPM.
	return f64(frame) * math.round(pos.tempo * 1000) / (60000 * pos.rate)
}
