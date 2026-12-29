package api

import "../files"
import "../model"
import "../session"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

QUERY_DEFAULT_LIMIT :: 64
QUERY_MAX_LIMIT :: 512

@(private = "file")
Query_Kind :: enum {
	Tracks,
	Patterns,
	Clips,
	Blends,
	Notes,
	Samples,
	Routes,
	Effects,
	Presets,
	Freezes,
	Prints,
	Tempos,
	Meters,
	Automation,
	Expression,
	Track_Delays,
	Articulations,
	CC_Fanout,
	Macros,
	Plugin_Slots,
	Track_Colors,
	Track_Groups,
	Note_Details,
}

@(private = "file")
Query_Field :: enum {
	Id,
	Name,
	Gain_Db,
	Output_Gain_Db,
	MIDI_Channel,
	Pan,
	Muted,
	Solo,
	Length,
	Notes,
	Clips,
	Track,
	Pattern,
	Sample,
	Preset,
	Tick,
	Tempo_Milli,
	Frame_48k,
	Bar,
	Numerator,
	Denominator,
	Beat_Ticks,
	Bar_Ticks,
	Start_Tick,
	End_Tick,
	From,
	To,
	From_Track,
	To_Track,
	Milliseconds,
	Key,
	Velocity,
	Duration,
	Loop_Start,
	Loop_End,
	Source,
	Destination,
	Send,
	Index,
	Kind,
	Asset,
	Bypassed,
	Parameters,
	Parameter,
	Value,
	Shape,
	Phase,
	Expression,
	Track_Name,
	Pattern_Name,
	Audio,
	Format,
	Class_ID,
	SHA256,
	Bytes,
	Frames,
	State,
	Current,
	Missing,
	Source_SHA256,
	Media_SHA256,
	WAV_SHA256,
	Delay_Ms,
	Keyswitch,
	Articulation,
	CC,
	Bipolar,
	Targets,
	Role,
	Module_Path,
	Multi_Out_Bus,
	Color,
	Collapsed,
	Tracks,
	Note,
	Fine_Pitch,
	Slide,
}

@(private = "file")
Query_Field_Spec :: struct {
	name:  string,
	field: Query_Field,
}

@(private = "file")
Query_Reply :: struct {
	ok:       bool,
	revision: int,
	kind:     string,
	fields:   []string,
	total:    int,
	offset:   int,
	limit:    int,
	returned: int,
	has_more: bool,
	items:    []json.Object,
}

@(private)
query_arguments :: proc(obj: json.Object) -> string {
	return arguments(
		obj,
		"kind",
		"fields",
		"pattern",
		"track",
		"parameter",
		"sample",
		"min_key",
		"max_key",
		"min_velocity",
		"max_velocity",
		"search",
		"start_tick",
		"end_tick",
		"offset",
		"limit",
		"expected_revision",
	)
}

// Read-only filtered, projected, paginated entity query over a validated project.
query :: proc(p: ^model.Project, r: int, obj: json.Object, root: string) -> ([]byte, bool) {
	if p == nil {return failure("project", "no project", r)}
	if why := query_arguments(obj); why != "" {
		return failure("invalid", why, r)
	}

	kind_str, _ := obj["kind"].(string)
	kind, kind_ok := query_parse_kind(kind_str)
	if !kind_ok {
		return failure(
			"invalid",
			"expected kind: tracks, patterns, clips, blends, notes, expression, samples, routes, effects, presets, freezes, prints, tempos, meters, automation, track_delays, articulations, cc_fanout, macros, plugin_slots, track_colors, track_groups or note_details",
			r,
		)
	}

	offset := number(obj, "offset", 0)
	limit := number(obj, "limit", QUERY_DEFAULT_LIMIT)
	if offset < 0 {return failure("invalid", "offset must be >= 0", r)}
	if limit < 1 || limit > QUERY_MAX_LIMIT {return failure("invalid", "limit must be 1..512", r)}

	// Strict filter combination checks.
	pattern_id, has_pattern := obj["pattern"].(string)
	track_id, has_track := obj["track"].(string)
	parameter, has_parameter := obj["parameter"].(string)
	sample_id, has_sample := obj["sample"].(string)
	search, has_search := obj["search"].(string)
	has_start := "start_tick" in obj
	has_end := "end_tick" in obj
	start_tick := number(obj, "start_tick", 0)
	end_tick := number(obj, "end_tick", 0)

	notes := session.Note_Filter {
		sample       = sample_id,
		start_tick   = start_tick,
		end_tick     = end_tick if has_end else model.MAX_TICK,
		min_key      = number(obj, "min_key", 0),
		max_key      = number(obj, "max_key", 127),
		min_velocity = number(obj, "min_velocity", 1),
		max_velocity = number(obj, "max_velocity", 127),
	}
	if "min_key" in obj || "max_key" in obj || "min_velocity" in obj || "max_velocity" in obj {
		if kind != .Notes || !has_pattern {
			return failure("invalid", "key and velocity filters require notes and a pattern", r)
		}
		if !session.valid_note_bounds(notes) {
			return failure(
				"invalid",
				"expected ordered key (0..127) and velocity (1..127) bounds",
				r,
			)
		}
	}
	if has_pattern &&
	   kind != .Clips &&
	   kind != .Notes &&
	   kind != .Expression &&
	   kind != .Note_Details {
		return failure(
			"invalid",
			"pattern filter is only supported for clips, notes, expression and note_details",
			r,
		)
	}
	if has_track &&
	   kind != .Clips &&
	   kind != .Blends &&
	   kind != .Routes &&
	   kind != .Effects &&
	   kind != .Presets &&
	   kind != .Freezes &&
	   kind != .Prints &&
	   kind != .Automation &&
	   kind != .Track_Delays &&
	   kind != .Articulations &&
	   kind != .CC_Fanout &&
	   kind != .Macros &&
	   kind != .Plugin_Slots &&
	   kind != .Track_Colors &&
	   kind != .Track_Groups {
		return failure(
			"invalid",
			"track filter is only supported for clips, blends, routes, effects, presets, freezes, prints, automation, track_delays, articulations, cc_fanout, macros, plugin_slots, track_colors and track_groups",
			r,
		)
	}
	if has_parameter && (kind != .Automation || !model.valid_automation_parameter(parameter)) {
		return failure(
			"invalid",
			"parameter filter requires automation and gain_db, pan or macro:<id>",
			r,
		)
	}
	if has_sample && kind != .Notes && kind != .Freezes {
		return failure("invalid", "sample filter is only supported for notes and freezes", r)
	}
	if (has_start || has_end) &&
	   kind != .Clips &&
	   kind != .Blends &&
	   kind != .Notes &&
	   kind != .Automation &&
	   kind != .Tempos &&
	   kind != .Meters &&
	   kind != .Expression {
		return failure(
			"invalid",
			"tick range filters are only supported for clips, blends, notes, expression, tempos, meters and automation",
			r,
		)
	}
	if has_start && (start_tick < 0 || start_tick > model.MAX_TICK) {
		return failure("invalid", "start_tick outside timeline", r)
	}
	last_end := model.MAX_TICK + int(kind == .Automation || kind == .Expression)
	if has_end && (end_tick < 1 || end_tick > last_end) {
		return failure("invalid", fmt.aprintf("end_tick must be 1..%d", last_end), r)
	}
	if has_start && has_end && end_tick <= start_tick {
		return failure("invalid", "end_tick must be greater than start_tick", r)
	}
	if has_search &&
	   (kind == .Tempos ||
			   kind ==
				   .Meters) {return failure("invalid", "use tick range filters for tempos and meters", r)}
	if has_search && !model.valid_name(search) {
		return failure("invalid", "search must be 1..128 printable UTF-8 bytes", r)
	}

	pattern_idx := -1
	if has_pattern {
		if !model.valid_id(pattern_id) {return failure("invalid", "invalid pattern ID", r)}
		pattern_idx = model.index(p.patterns, pattern_id)
		if pattern_idx < 0 {return failure("invalid", "unknown pattern", r)}
	}
	if has_track && !((kind == .Effects || kind == .Plugin_Slots) && track_id == "@master") {
		if !model.valid_id(track_id) {return failure("invalid", "invalid track ID", r)}
		if model.index(p.tracks, track_id) < 0 {return failure("invalid", "unknown track", r)}
	}
	if has_sample {
		if !model.valid_id(sample_id) {return failure("invalid", "invalid sample ID", r)}
		if model.index(p.samples, sample_id) < 0 {return failure("invalid", "unknown sample", r)}
	}

	fields_raw, _ := obj["fields"].(string)
	field_names, field_ids, selected, ferr := query_parse_fields(kind, kind_str, fields_raw)
	if ferr != "" {return failure("invalid", ferr, r)}

	items := make([dynamic]json.Object, 0, min(limit, 64))
	total := 0

	@(static) track_color_specs := [?]Query_Field_Spec{{"track", .Track}, {"color", .Color}}
	@(static) track_group_specs := [?]Query_Field_Spec {
		{"id", .Id},
		{"name", .Name},
		{"color", .Color},
		{"collapsed", .Collapsed},
		{"tracks", .Tracks},
	}
	@(static) note_detail_specs := [?]Query_Field_Spec {
		{"pattern", .Pattern},
		{"note", .Note},
		{"pan", .Pan},
		{"fine_pitch", .Fine_Pitch},
		{"slide", .Slide},
	}
	switch kind {
	case .Tracks:
		clip_counts: map[string]int
		if .Clips in selected {
			clip_counts = make(map[string]int, len(p.tracks))
			for c in p.clips {clip_counts[c.track] += 1}
		}
		for t in p.tracks {
			if has_search &&
			   !query_contains_fold(t.id, search) &&
			   !query_contains_fold(t.name, search) {
				continue
			}
			if total >= offset && len(items) < limit {
				row := make(json.Object, len(field_ids))
				for f, i in field_ids {
					key := field_names[i]
					#partial switch f {
					case .Id:
						row[key] = t.id
					case .Name:
						row[key] = t.name
					case .Gain_Db:
						row[key] = t.gain_db
					case .Output_Gain_Db:
						row[key] = t.output_gain_db
					case .MIDI_Channel:
						row[key] = i64(t.midi_channel)
					case .Pan:
						row[key] = t.pan
					case .Muted:
						row[key] = t.muted
					case .Solo:
						row[key] = t.solo
					case .Clips:
						row[key] = i64(clip_counts[t.id])
					case .Delay_Ms:
						row[key] = model.track_delay_ms(p, t.id)
					case .Color:
						row[key] = model.track_color_hex(p, t.id)
					}
				}
				append(&items, row)
			}
			total += 1
		}

	case .Patterns:
		clip_counts: map[string]int
		if .Clips in selected {
			clip_counts = make(map[string]int, len(p.patterns))
			for c in p.clips {clip_counts[c.pattern] += 1}
		}
		for pat in p.patterns {
			if has_search &&
			   !query_contains_fold(pat.id, search) &&
			   !query_contains_fold(pat.name, search) {
				continue
			}
			if total >= offset && len(items) < limit {
				row := make(json.Object, len(field_ids))
				for f, i in field_ids {
					key := field_names[i]
					#partial switch f {
					case .Id:
						row[key] = pat.id
					case .Name:
						row[key] = pat.name
					case .Length:
						row[key] = i64(pat.length)
					case .Notes:
						row[key] = i64(len(pat.notes))
					case .Expression:
						row[key] = i64(len(pat.expression))
					case .Clips:
						row[key] = i64(clip_counts[pat.id])
					}
				}
				append(&items, row)
			}
			total += 1
		}

	case .Samples:
		note_counts: map[string]int
		if .Notes in selected {
			note_counts = make(map[string]int, len(p.samples))
			for pat in p.patterns {
				for n in pat.notes {note_counts[n.sample] += 1}
			}
		}
		for s in p.samples {
			if has_search &&
			   !query_contains_fold(s.id, search) &&
			   !query_contains_fold(s.name, search) {
				continue
			}
			if total >= offset && len(items) < limit {
				row := make(json.Object, len(field_ids))
				for f, i in field_ids {
					key := field_names[i]
					#partial switch f {
					case .Id:
						row[key] = s.id
					case .Name:
						row[key] = s.name
					case .Kind:
						row[key] = s.kind
					case .Preset:
						row[key] = s.preset
					case .Loop_Start:
						row[key] = i64(s.loop_start)
					case .Loop_End:
						row[key] = i64(s.loop_end)
					case .Notes:
						row[key] = i64(note_counts[s.id])
					}
				}
				append(&items, row)
			}
			total += 1
		}

	case .Clips:
		need_len := has_start || has_end || (.Length in selected) || (.End_Tick in selected)
		pat_len: map[string]int
		if need_len {
			pat_len = make(map[string]int, len(p.patterns))
			for pat in p.patterns {pat_len[pat.id] = pat.length}
		}
		track_names, pattern_names: map[string]string
		if .Track_Name in selected {
			track_names = make(map[string]string, len(p.tracks))
			for track in p.tracks {track_names[track.id] = track.name}
		}
		if .Pattern_Name in selected {
			pattern_names = make(map[string]string, len(p.patterns))
			for pattern in p.patterns {pattern_names[pattern.id] = pattern.name}
		}
		for c in p.clips {
			if has_track && c.track != track_id {continue}
			if has_pattern && c.pattern != pattern_id {continue}
			if has_search && !query_contains_fold(c.id, search) {continue}
			length := model.clip_length(p, c, pat_len[c.pattern]) if need_len else 0
			clip_end := c.tick + length
			if has_start && clip_end <= start_tick {continue}
			if has_end && c.tick >= end_tick {continue}
			if total >= offset && len(items) < limit {
				row := make(json.Object, len(field_ids))
				for f, i in field_ids {
					key := field_names[i]
					#partial switch f {
					case .Id:
						row[key] = c.id
					case .Track:
						row[key] = c.track
					case .Pattern:
						row[key] = c.pattern
					case .Track_Name:
						row[key] = track_names[c.track]
					case .Pattern_Name:
						row[key] = pattern_names[c.pattern]
					case .Audio:
						row[key] = query_audio_clip(p, c.id)
					case .Tick:
						row[key] = i64(c.tick)
					case .Length:
						row[key] = i64(length)
					case .End_Tick:
						row[key] = i64(clip_end)
					case .Muted:
						row[key] = c.muted
					}
				}
				append(&items, row)
			}
			total += 1
		}

	case .Blends:
		if len(p.blends) == 0 {break}
		clip_tracks: map[string]string
		if has_track || .From_Track in selected || .To_Track in selected {
			clip_tracks = make(map[string]string, len(p.clips))
			for c in p.clips {clip_tracks[c.id] = c.track}
		}
		for b in p.blends {
			if has_track &&
			   clip_tracks[b.from] != track_id &&
			   clip_tracks[b.to] != track_id {continue}
			if has_start && b.end_tick <= start_tick ||
			   has_end && b.start_tick >= end_tick {continue}
			if has_search &&
			   !query_contains_fold(b.from, search) &&
			   !query_contains_fold(b.to, search) {continue}
			if total >= offset && len(items) < limit {
				row := make(json.Object, len(field_ids))
				for f, i in field_ids {
					key := field_names[i]
					#partial switch f {
					case .From:
						row[key] = b.from
					case .To:
						row[key] = b.to
					case .From_Track:
						row[key] = clip_tracks[b.from]
					case .To_Track:
						row[key] = clip_tracks[b.to]
					case .Start_Tick:
						row[key] = i64(b.start_tick)
					case .End_Tick:
						row[key] = i64(b.end_tick)
					case .Milliseconds:
						row[key] = i64(b.milliseconds)
					}
				}
				append(&items, row)
			}
			total += 1
		}

	case .Expression:
		for &pat in p.patterns {
			if has_pattern && pat.id != pattern_id {continue}
			for &event, idx in pat.expression {
				if event.tick < start_tick || has_end && event.tick >= end_tick {continue}
				if has_search &&
				   !query_contains_fold(event.id, search) &&
				   !query_contains_fold(event.kind, search) {continue}
				if total >= offset && len(items) < limit {
					row := make(json.Object, len(field_ids))
					for f, i in field_ids {
						key := field_names[i]
						#partial switch f {
						case .Pattern:
							row[key] = pat.id
						case .Id:
							row[key] = event.id
						case .Tick:
							row[key] = i64(event.tick)
						case .Kind:
							row[key] = event.kind
						case .Value:
							row[key] = i64(event.value)
						case .Phase:
							row[key] = event.phase
						case .Index:
							row[key] = i64(idx)
						}
					}
					append(&items, row)
				}
				total += 1
			}
		}
	case .Notes:
		first_pat := pattern_idx if pattern_idx >= 0 else 0
		last_pat := pattern_idx + 1 if pattern_idx >= 0 else len(p.patterns)
		for pi in first_pat ..< last_pat {
			pat := p.patterns[pi]
			for n in pat.notes {
				if !session.note_matches(notes, n) {continue}
				if has_search && !query_contains_fold(n.id, search) {continue}
				if total >= offset && len(items) < limit {
					row := make(json.Object, len(field_ids))
					for f, i in field_ids {
						key := field_names[i]
						#partial switch f {
						case .Pattern:
							row[key] = pat.id
						case .Id:
							row[key] = n.id
						case .Sample:
							row[key] = n.sample
						case .Tick:
							row[key] = i64(n.tick)
						case .End_Tick:
							row[key] = i64(n.tick + n.duration)
						case .Key:
							row[key] = i64(n.key)
						case .Velocity:
							row[key] = i64(n.velocity)
						case .Duration:
							row[key] = i64(n.duration)
						case .Articulation:
							row[key] = n.articulation
						}
					}
					append(&items, row)
				}
				total += 1
			}
		}

	case .Effects:
		positions := make(map[string]int)
		for &fx in p.effects {
			track := fx.track if fx.track != "" else "@master"
			index := positions[track]
			positions[track] += 1
			if has_track && track != track_id {continue}
			if has_search &&
			   !query_contains_fold(fx.id, search) &&
			   !query_contains_fold(fx.kind, search) &&
			   !query_contains_fold(track, search) &&
			   !query_contains_fold(fx.asset, search) {continue}
			if total >= offset && len(items) < limit {
				row := make(json.Object, len(field_ids))
				for f, i in field_ids {
					key := field_names[i]
					#partial switch f {
					case .Id:
						row[key] = fx.id
					case .Track:
						row[key] = track
					case .Index:
						row[key] = i64(index)
					case .Kind:
						row[key] = fx.kind
					case .Asset:
						row[key] = fx.asset
					case .Bypassed:
						row[key] = fx.bypassed
					case .Parameters:
						row[key] = effect_values(&fx)
					}
				}
				append(&items, row)
			}
			total += 1
		}

	case .Tempos:
		// Tick zero is the project tempo, so a constant project has one row.
		// Ranges match changes, including one exactly at the lower bound.
		clock := model.clock(p)
		lo := -1 if start_tick == 0 else model.tempo_index(clock, start_tick - 1) + 1
		hi := model.tempo_index(clock, end_tick - 1) + 1 if has_end else len(clock.points)
		total = hi - lo
		first := lo + min(offset, total)
		for i in first ..< min(first + limit, hi) {
			tick, milli := 0, clock.base_milli
			if i >= 0 {tick, milli = clock.points[i].tick, clock.points[i].tempo_milli}
			row := make(json.Object, len(field_ids))
			for field, j in field_ids {
				key := field_names[j]
				#partial switch field {
				case .Tick:
					row[key] = i64(tick)
				case .Tempo_Milli:
					row[key] = i64(milli)
				case .Frame_48k:
					row[key] = i64(model.frame(tick, clock, 48000))
				}
			}
			append(&items, row)
		}
	case .Meters:
		grid := model.meter_map(p)
		lo := -1 if start_tick == 0 else model.meter_index(grid, start_tick - 1) + 1
		hi := model.meter_index(grid, end_tick - 1) + 1 if has_end else len(grid.points)
		total = hi - lo
		first := lo + min(offset, total)
		for i in first ..< min(first + limit, hi) {
			tick := 0 if i < 0 else grid.points[i].tick
			bar := model.bar_at(grid, tick)
			row := make(json.Object, len(field_ids))
			for field, j in field_ids {
				key := field_names[j]
				#partial switch field {
				case .Tick:
					row[key] = i64(tick)
				case .Bar:
					row[key] = i64(bar.number)
				case .Numerator:
					row[key] = i64(bar.meter.numerator)
				case .Denominator:
					row[key] = i64(bar.meter.denominator)
				case .Beat_Ticks:
					row[key] = i64(bar.beat_ticks)
				case .Bar_Ticks:
					row[key] = i64(model.bar_ticks(bar.meter))
				case .Frame_48k:
					row[key] = i64(model.frame(tick, model.clock(p), 48000))
				}
			}
			append(&items, row)
		}
	case .Prints:
		// Only live status columns need to read and verify the media.
		view: ^Print_Inspector
		defer if view != nil {files.close(view.assets)}
		check_source := .State in selected || .Current in selected
		check_file := .State in selected || .Missing in selected
		for &effect in p.prints {
			if has_track && effect.track != track_id {continue}
			if has_search &&
			   !query_contains_fold(effect.track, search) &&
			   !query_contains_fold(effect.preset, search) {continue}
			if total >= offset && len(items) < limit {
				status: Print_Info
				if check_source || check_file {
					if view == nil {
						view = new(Print_Inspector)
						view.assets = files.subdir(root, "assets")
					}
					status = inspect_print(view, p, &effect, check_source, check_file)
				}
				row := make(json.Object, len(field_ids))
				for field, i in field_ids {
					key := field_names[i]
					#partial switch field {
					case .Track:
						row[key] = effect.track
					case .Preset:
						row[key] = effect.preset
					case .State:
						row[key] = status.state
					case .Frames:
						row[key] = i64(effect.frames)
					case .Bypassed:
						row[key] = effect.bypassed
					case .Current:
						row[key] = status.current
					case .Missing:
						row[key] = status.missing
					case .WAV_SHA256:
						row[key] = effect.wav_sha256
					case .Source_SHA256:
						row[key] = effect.source_sha256
					case .Media_SHA256:
						row[key] = effect.media_sha256
					}
				}
				append(&items, row)
			}
			total += 1
		}
	case .Freezes:
		for &f in p.freezes {
			if has_track && f.track != track_id || has_sample && f.sample != sample_id {continue}
			if has_search &&
			   !query_contains_fold(f.track, search) &&
			   !query_contains_fold(f.sample, search) {continue}
			if total >= offset && len(items) < limit {
				row := make(json.Object, len(field_ids))
				current := model.freeze_current(p, &f)
				for field, i in field_ids {
					key := field_names[i]
					#partial switch field {
					case .Track:
						row[key] = f.track
					case .Sample:
						row[key] = f.sample
					case .State:
						row[key] = freeze_state(p, &f, current)
					case .Frames:
						row[key] = i64(f.frames)
					case .Bypassed:
						row[key] = f.bypassed
					case .Current:
						row[key] = current
					case .WAV_SHA256:
						row[key] = f.wav_sha256
					case .Source_SHA256:
						row[key] = f.source_sha256
					}
				}
				append(&items, row)
			}
			total += 1
		}
	case .Presets:
		for preset in p.plugin_presets {
			if has_track && preset.track != track_id {continue}
			if has_search &&
			   !query_contains_fold(preset.name, search) &&
			   !query_contains_fold(preset.id, search) &&
			   !query_contains_fold(preset.class_id, search) &&
			   !query_contains_fold(preset.format, search) {continue}
			if total >= offset && len(items) < limit {
				row := make(json.Object, len(field_ids))
				for field, i in field_ids {
					key := field_names[i]
					#partial switch field {
					case .Id:
						row[key] = preset.id
					case .Name:
						row[key] = preset.name
					case .Format:
						row[key] = preset.format
					case .Class_ID:
						row[key] = preset.class_id
					case .Track:
						row[key] = preset.track
					case .SHA256:
						row[key] = preset.sha256
					case .Bytes:
						row[key] = i64(preset.bytes)
					}
				}
				append(&items, row)
			}
			total += 1
		}
	case .Automation:
		for lane in p.automation {
			if has_track && lane.track != track_id {continue}
			if has_parameter && lane.parameter != parameter {continue}
			name := p.tracks[model.index(p.tracks, lane.track)].name
			if has_search &&
			   !query_contains_fold(name, search) &&
			   !query_contains_fold(lane.track, search) &&
			   !query_contains_fold(lane.parameter, search) {continue}
			for point, index in lane.points {
				if has_start && point.tick < start_tick {continue}
				if has_end && point.tick >= end_tick {break}
				if total >= offset && len(items) < limit {
					row := make(json.Object, len(field_ids))
					for f, i in field_ids {
						key := field_names[i]
						#partial switch f {
						case .Track:
							row[key] = lane.track
						case .Track_Name:
							row[key] = name
						case .Parameter:
							row[key] = lane.parameter
						case .Bypassed:
							row[key] = lane.bypassed
						case .Index:
							row[key] = i64(index)
						case .Tick:
							row[key] = i64(point.tick)
						case .Value:
							row[key] = point.value
						case .Shape:
							row[key] = point.shape
						}
					}
					append(&items, row)
				}
				total += 1
			}
		}

	case .Routes:
		for rt in p.routes {
			if has_track && rt.source != track_id {continue}
			if has_search &&
			   !query_contains_fold(rt.source, search) &&
			   !query_contains_fold(rt.destination, search) {
				continue
			}
			if total >= offset && len(items) < limit {
				row := make(json.Object, len(field_ids))
				for f, i in field_ids {
					key := field_names[i]
					#partial switch f {
					case .Source:
						row[key] = rt.source
					case .Destination:
						row[key] = rt.destination
					case .Send:
						row[key] = rt.send
					case .Gain_Db:
						row[key] = rt.gain_db
					}
				}
				append(&items, row)
			}
			total += 1
		}

	case .Track_Delays:
		for td in p.track_delays {
			if has_track && td.track != track_id {continue}
			if has_search && !query_contains_fold(td.track, search) {continue}
			if total >= offset && len(items) < limit {
				row := make(json.Object, len(field_ids))
				for f, i in field_ids {
					key := field_names[i]
					#partial switch f {
					case .Track:
						row[key] = td.track
					case .Delay_Ms:
						row[key] = td.delay_ms
					}
				}
				append(&items, row)
			}
			total += 1
		}

	case .Articulations:
		for art in p.articulations {
			if has_track && art.track != track_id {continue}
			if has_search &&
			   !query_contains_fold(art.track, search) &&
			   !query_contains_fold(art.id, search) &&
			   !query_contains_fold(art.name, search) {continue}
			if total >= offset && len(items) < limit {
				row := make(json.Object, len(field_ids))
				for f, i in field_ids {
					key := field_names[i]
					#partial switch f {
					case .Track:
						row[key] = art.track
					case .Id:
						row[key] = art.id
					case .Name:
						row[key] = art.name
					case .MIDI_Channel:
						row[key] = i64(art.midi_channel)
					case .Keyswitch:
						row[key] = i64(art.keyswitch)
					case .Delay_Ms:
						row[key] = art.delay_ms
					}
				}
				append(&items, row)
			}
			total += 1
		}

	case .CC_Fanout:
		for cf in p.cc_fanout {
			if has_track && cf.track != track_id {continue}
			if has_search && !query_contains_fold(cf.track, search) {continue}
			if total >= offset && len(items) < limit {
				row := make(json.Object, len(field_ids))
				for f, i in field_ids {
					key := field_names[i]
					#partial switch f {
					case .Track:
						row[key] = cf.track
					case .CC:
						row[key] = i64(cf.cc)
					}
				}
				append(&items, row)
			}
			total += 1
		}

	case .Macros:
		for m in p.macros {
			if has_track && m.track != track_id {continue}
			if has_search &&
			   !query_contains_fold(m.id, search) &&
			   !query_contains_fold(m.name, search) &&
			   !query_contains_fold(m.track, search) {continue}
			if total >= offset && len(items) < limit {
				row := make(json.Object, len(field_ids))
				for f, i in field_ids {
					key := field_names[i]
					#partial switch f {
					case .Id:
						row[key] = m.id
					case .Name:
						row[key] = m.name
					case .Track:
						row[key] = m.track
					case .Value:
						row[key] = m.value
					case .Bipolar:
						row[key] = m.bipolar
					case .Targets:
						arr := make(json.Array, len(m.targets))
						for t, j in m.targets {
							tobj := make(json.Object, 7)
							tobj["kind"] = t.kind
							tobj["track"] = t.track
							tobj["target"] = t.target
							tobj["param"] = t.param
							tobj["min"] = t.min
							tobj["max"] = t.max
							tobj["curve"] = t.curve
							arr[j] = tobj
						}
						row[key] = arr
					}
				}
				append(&items, row)
			}
			total += 1
		}

	case .Plugin_Slots:
		for sl in p.plugin_slots {
			owner := sl.track if sl.track != "" else "@master"
			if has_track && owner != track_id {continue}
			if has_search &&
			   !query_contains_fold(sl.id, search) &&
			   !query_contains_fold(sl.name, search) &&
			   !query_contains_fold(sl.format, search) &&
			   !query_contains_fold(sl.class_id, search) &&
			   !query_contains_fold(owner, search) {continue}
			if total >= offset && len(items) < limit {
				row := make(json.Object, len(field_ids))
				for f, i in field_ids {
					key := field_names[i]
					#partial switch f {
					case .Id:
						row[key] = sl.id
					case .Track:
						row[key] = owner
					case .Name:
						row[key] = sl.name
					case .Role:
						row[key] = sl.role
					case .Format:
						row[key] = sl.format
					case .Class_ID:
						row[key] = sl.class_id
					case .Module_Path:
						row[key] = sl.module_path
					case .Preset:
						row[key] = sl.preset
					case .Bypassed:
						row[key] = sl.bypassed
					case .Multi_Out_Bus:
						row[key] = i64(sl.multi_out_bus)
					case .Parameters:
						pobj := make(json.Object, len(sl.parameters))
						for prm in sl.parameters {pobj[prm.name] = prm.value}
						row[key] = pobj
					}
				}
				append(&items, row)
			}
			total += 1
		}

	case .Track_Colors:
		for tc in p.track_colors {
			if has_track && tc.track != track_id {continue}
			if has_search &&
			   !query_contains_fold(tc.track, search) &&
			   !query_contains_fold(tc.color, search) {continue}
			if total >= offset && len(items) < limit {
				row := make(json.Object, len(field_ids))
				for f, i in field_ids {
					key := field_names[i]
					#partial switch f {
					case .Track:
						row[key] = tc.track
					case .Color:
						row[key] = tc.color
					}
				}
				append(&items, row)
			}
			total += 1
		}

	case .Track_Groups:
		for g in p.track_groups {
			if has_track {
				found := false
				for tid in g.tracks {if tid == track_id {found = true; break}}
				if !found {continue}
			}
			if has_search &&
			   !query_contains_fold(g.id, search) &&
			   !query_contains_fold(g.name, search) {continue}
			if total >= offset && len(items) < limit {
				row := make(json.Object, len(field_ids))
				for f, i in field_ids {
					key := field_names[i]
					#partial switch f {
					case .Id:
						row[key] = g.id
					case .Name:
						row[key] = g.name
					case .Color:
						row[key] = g.color
					case .Collapsed:
						row[key] = g.collapsed
					case .Tracks:
						arr := make(json.Array, len(g.tracks))
						for tid, j in g.tracks {arr[j] = tid}
						row[key] = arr
					}
				}
				append(&items, row)
			}
			total += 1
		}

	case .Note_Details:
		for nd in p.note_details {
			if has_pattern && nd.pattern != pattern_id {continue}
			if has_search &&
			   !query_contains_fold(nd.pattern, search) &&
			   !query_contains_fold(nd.note, search) {continue}
			if total >= offset && len(items) < limit {
				row := make(json.Object, len(field_ids))
				for f, i in field_ids {
					key := field_names[i]
					#partial switch f {
					case .Pattern:
						row[key] = nd.pattern
					case .Note:
						row[key] = nd.note
					case .Pan:
						row[key] = nd.pan
					case .Fine_Pitch:
						row[key] = nd.fine_pitch
					case .Slide:
						row[key] = nd.slide
					}
				}
				append(&items, row)
			}
			total += 1
		}
	}

	return reply(
		Query_Reply {
			ok = true,
			revision = r,
			kind = kind_str,
			fields = field_names,
			total = total,
			offset = offset,
			limit = limit,
			returned = len(items),
			has_more = offset + len(items) < total,
			items = items[:],
		},
	)
}

@(private = "file")
QUERY_NAMES := [Query_Kind]string {
	.Tracks        = "tracks",
	.Patterns      = "patterns",
	.Clips         = "clips",
	.Blends        = "blends",
	.Notes         = "notes",
	.Samples       = "samples",
	.Routes        = "routes",
	.Effects       = "effects",
	.Automation    = "automation",
	.Expression    = "expression",
	.Presets       = "presets",
	.Freezes       = "freezes",
	.Prints        = "prints",
	.Tempos        = "tempos",
	.Meters        = "meters",
	.Track_Delays  = "track_delays",
	.Articulations = "articulations",
	.CC_Fanout     = "cc_fanout",
	.Macros        = "macros",
	.Plugin_Slots  = "plugin_slots",
	.Track_Colors  = "track_colors",
	.Track_Groups  = "track_groups",
	.Note_Details  = "note_details",
}

@(private = "file")
query_parse_kind :: proc(s: string) -> (Query_Kind, bool) {
	for name, kind in QUERY_NAMES {
		if s == name {return kind, true}
	}
	return {}, false
}

Query_Schema :: struct {
	fields, defaults: []string,
}

query_schema :: proc() -> map[string]Query_Schema {
	out := make(map[string]Query_Schema, len(QUERY_NAMES))
	for name, kind in QUERY_NAMES {
		specs, count := query_kind_specs(kind)
		fields := make([]string, len(specs))
		for spec, i in specs {fields[i] = spec.name}
		out[name] = {fields, fields[:count]}
	}
	return out
}

@(private = "file")
query_audio_clip :: proc(p: ^model.Project, id: string) -> json.Value {
	a, found := model.audio_clip(p, id)
	if !found {return json.Null{}}
	out := make(json.Object, 12)
	out["id"] = a.id
	out["sample"] = a.sample
	out["rate"] = i64(a.rate)
	out["frames"] = i64(a.frames)
	out["origin_tick"] = i64(a.origin_tick)
	out["origin_frame"] = i64(a.origin_frame)
	out["start_frame"] = i64(a.start_frame)
	out["end_frame"] = i64(a.end_frame)
	out["fade_in"] = i64(a.fade_in)
	out["fade_out"] = i64(a.fade_out)
	out["fade_start"] = i64(a.fade_start)
	out["fade_end"] = i64(a.fade_end)
	return out
}

@(private = "file")
query_kind_specs :: proc(kind: Query_Kind) -> (allowed: []Query_Field_Spec, defaults: int) {
	@(static) track_specs := [?]Query_Field_Spec {
		{"id", .Id},
		{"name", .Name},
		{"gain_db", .Gain_Db},
		{"pan", .Pan},
		{"muted", .Muted},
		{"solo", .Solo},
		{"clips", .Clips},
		{"output_gain_db", .Output_Gain_Db},
		{"midi_channel", .MIDI_Channel},
		{"delay_ms", .Delay_Ms},
		{"color", .Color},
	}
	@(static) pattern_specs := [?]Query_Field_Spec {
		{"id", .Id},
		{"name", .Name},
		{"length", .Length},
		{"notes", .Notes},
		{"clips", .Clips},
		{"expression", .Expression},
	}
	@(static) meter_specs := [?]Query_Field_Spec {
		{"tick", .Tick},
		{"bar", .Bar},
		{"numerator", .Numerator},
		{"denominator", .Denominator},
		{"beat_ticks", .Beat_Ticks},
		{"bar_ticks", .Bar_Ticks},
		{"frame_48k", .Frame_48k},
	}

	@(static) tempo_specs := [?]Query_Field_Spec {
		{"tick", .Tick},
		{"tempo_milli", .Tempo_Milli},
		{"frame_48k", .Frame_48k},
	}
	@(static) sample_specs := [?]Query_Field_Spec {
		{"id", .Id},
		{"name", .Name},
		{"kind", .Kind},
		{"loop_start", .Loop_Start},
		{"loop_end", .Loop_End},
		{"preset", .Preset},
		{"notes", .Notes},
	}
	@(static) clip_specs := [?]Query_Field_Spec {
		{"id", .Id},
		{"track", .Track},
		{"pattern", .Pattern},
		{"tick", .Tick},
		{"end_tick", .End_Tick},
		{"muted", .Muted},
		{"length", .Length},
		{"track_name", .Track_Name},
		{"pattern_name", .Pattern_Name},
		{"audio", .Audio},
	}
	@(static) blend_specs := [?]Query_Field_Spec {
		{"from", .From},
		{"to", .To},
		{"from_track", .From_Track},
		{"to_track", .To_Track},
		{"start_tick", .Start_Tick},
		{"end_tick", .End_Tick},
		{"milliseconds", .Milliseconds},
	}
	@(static) expression_specs := [?]Query_Field_Spec {
		{"pattern", .Pattern},
		{"id", .Id},
		{"tick", .Tick},
		{"kind", .Kind},
		{"value", .Value},
		{"phase", .Phase},
		{"index", .Index},
	}
	@(static) note_specs := [?]Query_Field_Spec {
		{"pattern", .Pattern},
		{"id", .Id},
		{"tick", .Tick},
		{"key", .Key},
		{"velocity", .Velocity},
		{"duration", .Duration},
		{"sample", .Sample},
		{"end_tick", .End_Tick},
		{"articulation", .Articulation},
	}
	@(static) effect_specs := [?]Query_Field_Spec {
		{"track", .Track},
		{"index", .Index},
		{"id", .Id},
		{"kind", .Kind},
		{"bypassed", .Bypassed},
		{"asset", .Asset},
		{"parameters", .Parameters},
	}
	@(static) freeze_specs := [?]Query_Field_Spec {
		{"track", .Track},
		{"sample", .Sample},
		{"state", .State},
		{"frames", .Frames},
		{"bypassed", .Bypassed},
		{"current", .Current},
		{"wav_sha256", .WAV_SHA256},
		{"source_sha256", .Source_SHA256},
	}
	@(static) print_specs := [?]Query_Field_Spec {
		{"track", .Track},
		{"preset", .Preset},
		{"state", .State},
		{"frames", .Frames},
		{"bypassed", .Bypassed},
		{"current", .Current},
		{"missing", .Missing},
		{"wav_sha256", .WAV_SHA256},
		{"source_sha256", .Source_SHA256},
		{"media_sha256", .Media_SHA256},
	}
	@(static) preset_specs := [?]Query_Field_Spec {
		{"id", .Id},
		{"name", .Name},
		{"track", .Track},
		{"format", .Format},
		{"class_id", .Class_ID},
		{"sha256", .SHA256},
		{"bytes", .Bytes},
	}
	@(static) automation_specs := [?]Query_Field_Spec {
		{"track", .Track},
		{"parameter", .Parameter},
		{"tick", .Tick},
		{"value", .Value},
		{"shape", .Shape},
		{"bypassed", .Bypassed},
		{"index", .Index},
		{"track_name", .Track_Name},
	}
	@(static) route_specs := [?]Query_Field_Spec {
		{"source", .Source},
		{"destination", .Destination},
		{"send", .Send},
		{"gain_db", .Gain_Db},
	}
	@(static) track_delay_specs := [?]Query_Field_Spec{{"track", .Track}, {"delay_ms", .Delay_Ms}}
	@(static) articulation_specs := [?]Query_Field_Spec {
		{"track", .Track},
		{"id", .Id},
		{"name", .Name},
		{"midi_channel", .MIDI_Channel},
		{"keyswitch", .Keyswitch},
		{"delay_ms", .Delay_Ms},
	}
	@(static) cc_fanout_specs := [?]Query_Field_Spec{{"track", .Track}, {"cc", .CC}}
	@(static) macro_specs := [?]Query_Field_Spec {
		{"id", .Id},
		{"name", .Name},
		{"track", .Track},
		{"value", .Value},
		{"bipolar", .Bipolar},
		{"targets", .Targets},
	}
	@(static) plugin_slot_specs := [?]Query_Field_Spec {
		{"id", .Id},
		{"track", .Track},
		{"name", .Name},
		{"role", .Role},
		{"format", .Format},
		{"class_id", .Class_ID},
		{"bypassed", .Bypassed},
		{"module_path", .Module_Path},
		{"preset", .Preset},
		{"multi_out_bus", .Multi_Out_Bus},
		{"parameters", .Parameters},
	}
	@(static) track_color_specs := [?]Query_Field_Spec{{"track", .Track}, {"color", .Color}}
	@(static) track_group_specs := [?]Query_Field_Spec {
		{"id", .Id},
		{"name", .Name},
		{"color", .Color},
		{"collapsed", .Collapsed},
		{"tracks", .Tracks},
	}
	@(static) note_detail_specs := [?]Query_Field_Spec {
		{"pattern", .Pattern},
		{"note", .Note},
		{"pan", .Pan},
		{"fine_pitch", .Fine_Pitch},
		{"slide", .Slide},
	}
	switch kind {
	case .Tracks:
		return track_specs[:], 6
	case .Patterns:
		return pattern_specs[:], 4
	case .Samples:
		return sample_specs[:], 5
	case .Clips:
		return clip_specs[:], 6
	case .Blends:
		return blend_specs[:], len(blend_specs)
	case .Notes:
		return note_specs[:], 7
	case .Expression:
		return expression_specs[:], len(expression_specs)
	case .Effects:
		return effect_specs[:], len(effect_specs)
	case .Freezes:
		return freeze_specs[:], 6
	case .Tempos:
		return tempo_specs[:], len(tempo_specs)
	case .Meters:
		return meter_specs[:], len(meter_specs)
	case .Prints:
		return print_specs[:], 7
	case .Presets:
		return preset_specs[:], 5
	case .Automation:
		return automation_specs[:], 6
	case .Routes:
		return route_specs[:], 4
	case .Track_Delays:
		return track_delay_specs[:], len(track_delay_specs)
	case .Articulations:
		return articulation_specs[:], len(articulation_specs)
	case .CC_Fanout:
		return cc_fanout_specs[:], len(cc_fanout_specs)
	case .Macros:
		return macro_specs[:], len(macro_specs)
	case .Plugin_Slots:
		return plugin_slot_specs[:], 7
	case .Track_Colors:
		return track_color_specs[:], len(track_color_specs)
	case .Track_Groups:
		return track_group_specs[:], len(track_group_specs)
	case .Note_Details:
		return note_detail_specs[:], len(note_detail_specs)
	}
	unreachable()
}

@(private = "file")
query_parse_fields :: proc(
	kind: Query_Kind,
	kind_str, raw: string,
) -> (
	names: []string,
	fields: []Query_Field,
	selected: bit_set[Query_Field],
	err: string,
) {
	allowed, defaults := query_kind_specs(kind)
	if raw == "" {
		names = make([]string, defaults)
		fields = make([]Query_Field, defaults)
		for i in 0 ..< defaults {
			names[i] = allowed[i].name
			fields[i] = allowed[i].field
			selected += {allowed[i].field}
		}
		return names, fields, selected, ""
	}
	out_names := make([dynamic]string, 0, len(allowed))
	out_fields := make([dynamic]Query_Field, 0, len(allowed))
	rest := raw
	for {
		sep := strings.index_byte(rest, ',')
		token := rest if sep < 0 else rest[:sep]
		if token == "" {return nil, nil, {}, "invalid empty field name"}
		found := false
		for spec in allowed {
			if spec.name != token {continue}
			if spec.field in selected {
				return nil, nil, {}, fmt.aprintf("duplicate field %q", token)
			}
			selected += {spec.field}
			append(&out_names, spec.name)
			append(&out_fields, spec.field)
			found = true
			break
		}
		if !found {
			return nil, nil, {}, fmt.aprintf("unknown %s field %q", kind_str, token)
		}
		if sep < 0 {break}
		rest = rest[sep + 1:]
	}
	return out_names[:], out_fields[:], selected, ""
}

// Allocation-free case-insensitive substring match for ASCII letters (UTF-8 exact otherwise).
@(private = "file")
query_contains_fold :: proc(haystack, needle: string) -> bool {
	if len(needle) == 0 {return true}
	if len(needle) > len(haystack) {return false}
	if !utf8.valid_string(haystack) {return false}
	limit := len(haystack) - len(needle)
	for i := 0; i <= limit; i += 1 {
		matched := true
		for j := 0; j < len(needle); j += 1 {
			a := haystack[i + j]
			b := needle[j]
			if a >= 'A' && a <= 'Z' {a += 32}
			if b >= 'A' && b <= 'Z' {b += 32}
			if a != b {matched = false; break}
		}
		if matched {return true}
	}
	return false
}
