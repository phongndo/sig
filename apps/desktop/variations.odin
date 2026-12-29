package main

import "../../src/model"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

Variation :: enum {
	Repeat,
	Clone,
	New,
	Unique,
	Remove,
}

@(private = "file")
MAX_NAME_BYTES :: 128

@(private = "file")
sanitize_name :: proc(raw, fallback: string) -> string {
	b: strings.Builder
	strings.builder_init(&b, context.temp_allocator)
	rest := raw
	for len(rest) > 0 {
		r, size := utf8.decode_rune_in_string(rest)
		rest = rest[size:]
		if r == utf8.RUNE_ERROR && size == 1 {continue}
		if r < 32 || r == 127 {continue}
		strings.write_rune(&b, r)
	}
	cleaned := strings.trim_space(strings.to_string(b))
	return cleaned if len(cleaned) > 0 else fallback
}

@(private = "file")
split_number_suffix :: proc(name: string) -> (base: string, next: int) {
	space := strings.last_index_byte(name, ' ')
	if space <= 0 || space + 1 >= len(name) {return name, 2}
	tail := name[space + 1:]
	if len(tail) > 9 || tail[0] < '1' || tail[0] > '9' {return name, 2}
	n := 0
	for i in 0 ..< len(tail) {
		c := tail[i]
		if c < '0' || c > '9' {return name, 2}
		n = n * 10 + int(c - '0')
	}
	prefix := strings.trim_right_space(name[:space])
	if len(prefix) == 0 {return name, 2}
	return prefix, n + 1
}

@(private = "file")
truncate_utf8 :: proc(s: string, limit: int) -> string {
	if limit <= 0 {return ""}
	if len(s) <= limit {return s}
	end := 0
	rest := s
	for len(rest) > 0 {
		_, size := utf8.decode_rune_in_string(rest)
		if end + size > limit {break}
		end += size
		rest = rest[size:]
	}
	return strings.trim_right_space(s[:end])
}

@(private = "file")
fresh_name :: proc(items: []$T, base, fallback: string, start: int) -> string {
	used := make(map[string]bool, len(items), context.temp_allocator)
	for item in items {used[item.name] = true}
	clean := sanitize_name(base, fallback)
	for n := max(1, start);; n += 1 {
		suffix := fmt.tprintf(" %d", n)
		prefix := truncate_utf8(clean, MAX_NAME_BYTES - len(suffix))
		if len(prefix) == 0 {prefix = fallback}
		candidate := fmt.tprintf("%s%s", prefix, suffix)
		if candidate not_in used {return candidate}
	}
}

@(private = "file")
clone_pattern_name :: proc(patterns: []model.Pattern, source_name: string) -> string {
	clean := sanitize_name(source_name, "Pattern")
	base, start := split_number_suffix(clean)
	return fresh_name(patterns, base, "Pattern", start)
}

@(private = "file")
total_notes :: proc(p: ^model.Project) -> int {
	total := 0
	for pat in p.patterns {total += len(pat.notes)}
	return total
}

@(private = "file")
next_free_bar :: proc(p: ^model.Project, track_id: string) -> (int, string) {
	max_end: i64 = 0
	found := false
	for clip in p.clips {
		if clip.track != track_id {continue}
		pi := model.index(p.patterns, clip.pattern)
		if pi < 0 {return 0, "clip references missing pattern"}
		pat := p.patterns[pi]
		if pat.length < 1 || pat.length > model.MAX_TICK {
			return 0, "invalid pattern length"
		}
		length := model.clip_length(p, clip, pat.length)
		if clip.tick < 0 || clip.tick > model.MAX_TICK - length {
			return 0, "clip outside timeline"
		}
		end := i64(clip.tick) + i64(length)
		if !found || end > max_end {
			max_end = end
			found = true
		}
	}
	if !found {return 0, "no clips on track"}
	next := model.bar_at(model.meter_map(p), int(max_end) - 1).end
	if next > model.MAX_TICK {return 0, "clip would exceed timeline limit"}
	return next, ""
}

// Build canonical comma-separated command strings for `edit` without mutating
// the snapshot or performing I/O. Returned strings live on context.temp_allocator.
variation_commands :: proc(
	p: ^model.Project,
	clip_index, revision: int,
	mode: Variation,
) -> (
	commands: string,
	selected_index: int,
	err: string,
) {
	if p == nil {return "", 0, "no project loaded"}
	if revision < 0 {return "", 0, "invalid revision"}

	switch mode {
	case .New:
		if len(p.tracks) >= model.MAX_ITEMS {return "", 0, "track limit reached"}
		if len(p.patterns) >= model.MAX_ITEMS {return "", 0, "pattern limit reached"}
		if len(p.clips) >= model.MAX_CLIPS {return "", 0, "clip limit reached"}
		track_id := fresh_id(p.tracks, "track", revision)
		pattern_id := fresh_id(p.patterns, "pattern", revision)
		clip_id := fresh_id(p.clips, "clip", revision)
		track_name := fresh_name(p.tracks, "Track", "Track", len(p.tracks) + 1)
		pattern_name := fresh_name(p.patterns, "Pattern", "Pattern", len(p.patterns) + 1)
		commands = fmt.tprint(encode(struct {
				op, id, name: string,
			}{"track.create", track_id, track_name}), encode(struct {
				op, id, name: string,
				bars:         int,
			}{"pattern.create", pattern_id, pattern_name, 1}), encode(struct {
				op, id, track, pattern: string,
				tick:                   int,
			}{"clip.insert", clip_id, track_id, pattern_id, 0}), sep = ",")
		// Pattern bars are nominal. A signature change can cut the first
		// placed bar short, so finish its exact length in the same edit.
		if b := model.bar_at(model.meter_map(p), 0); b.end < model.bar_ticks(p.meter) {
			commands = fmt.tprint(commands, encode(struct {
					op, id: string,
					length: int,
				}{"pattern.resize", pattern_id, b.end}), sep = ",")
		}
		return commands, len(p.clips), ""

	case .Repeat, .Clone, .Unique, .Remove:
		if len(p.clips) == 0 {return "", 0, "no clip selected"}
		if clip_index < 0 || clip_index >= len(p.clips) {
			return "", 0, "clip index out of range"
		}
		clip := p.clips[clip_index]
		if mode == .Remove {
			if !model.valid_id(clip.id) {return "", 0, "invalid clip ID"}
			commands = encode(struct {
				op, id: string,
			}{"clip.remove", clip.id})
			return commands, max(0, min(clip_index, len(p.clips) - 2)), ""
		}
		if !model.valid_id(clip.track) || model.index(p.tracks, clip.track) < 0 {
			return "", 0, "selected clip references missing track"
		}
		pi := model.index(p.patterns, clip.pattern)
		if pi < 0 || !model.valid_id(p.patterns[pi].id) {
			return "", 0, "selected clip references missing pattern"
		}
		pat := p.patterns[pi]
		if pat.length < 1 || pat.length > model.MAX_TICK {
			return "", 0, "invalid pattern length"
		}

		length := model.clip_length(p, clip, pat.length)
		if _, sliced := model.audio_clip(p, clip.id);
		   sliced && (mode == .Repeat || mode == .Clone) {
			if len(p.clips) >= model.MAX_CLIPS {return "", 0, "clip limit reached"}
			tick, why := next_free_bar(p, clip.track)
			if why != "" {return "", 0, why}
			if tick > model.MAX_TICK - length {return "", 0, "clip would exceed timeline limit"}
			id := fresh_id(p.clips, "clip", revision)
			return encode(struct {
					op, id, source: string,
					tick:           int,
					linked:         bool,
				}{"clip.duplicate", id, clip.id, tick, mode == .Repeat}), len(p.clips), ""
		}
		switch mode {
		case .Repeat:
			if len(p.clips) >= model.MAX_CLIPS {return "", 0, "clip limit reached"}
			tick, tick_err := next_free_bar(p, clip.track)
			if tick_err != "" {return "", 0, tick_err}
			if tick > model.MAX_TICK - length {
				return "", 0, "clip would exceed timeline limit"
			}
			clip_id := fresh_id(p.clips, "clip", revision)
			commands = encode(struct {
				op, id, track, pattern: string,
				tick:                   int,
				muted:                  bool,
			}{"clip.insert", clip_id, clip.track, clip.pattern, tick, clip.muted})
			return commands, len(p.clips), ""

		case .Clone:
			if len(p.patterns) >= model.MAX_ITEMS {return "", 0, "pattern limit reached"}
			if len(p.clips) >= model.MAX_CLIPS {return "", 0, "clip limit reached"}
			if len(pat.notes) > model.MAX_NOTES - total_notes(p) {
				return "", 0, "note limit reached"
			}
			tick, tick_err := next_free_bar(p, clip.track)
			if tick_err != "" {return "", 0, tick_err}
			if tick > model.MAX_TICK - length {
				return "", 0, "clip would exceed timeline limit"
			}
			pattern_id := fresh_id(p.patterns, "pattern", revision)
			pattern_name := clone_pattern_name(p.patterns, pat.name)
			clip_id := fresh_id(p.clips, "clip", revision)
			commands = fmt.tprint(encode(struct {
					op, id, name, source: string,
				}{"pattern.clone", pattern_id, pattern_name, pat.id}), encode(struct {
					op, id, track, pattern: string,
					tick:                   int,
					muted:                  bool,
				}{"clip.insert", clip_id, clip.track, pattern_id, tick, clip.muted}), sep = ",")
			return commands, len(p.clips), ""

		case .Unique:
			if !model.valid_id(clip.id) {return "", 0, "invalid clip ID"}
			if len(p.patterns) >= model.MAX_ITEMS {return "", 0, "pattern limit reached"}
			if len(pat.notes) > model.MAX_NOTES - total_notes(p) {
				return "", 0, "note limit reached"
			}
			if clip.tick < 0 || clip.tick > model.MAX_TICK - length {
				return "", 0, "clip outside timeline"
			}
			pattern_id := fresh_id(p.patterns, "pattern", revision)
			pattern_name := clone_pattern_name(p.patterns, pat.name)
			commands = fmt.tprint(encode(struct {
					op, id, name, source: string,
				}{"pattern.clone", pattern_id, pattern_name, pat.id}), encode(struct {
					op, id, pattern: string,
				}{"clip.assign", clip.id, pattern_id}), sep = ",")
			return commands, clip_index, ""

		case .New, .Remove:
			unreachable()
		}
	}

	return "", 0, "unknown variation"
}

// Linear gestures use the same atomic clip edits as the CLI. In particular,
// clip.resize detaches only the selected instance when its pattern is shared.
arrangement_commands :: proc(p: ^model.Project, d: Drag, revision: int) -> (string, int) {
	i := d.action.col
	track := p.tracks[d.row].id
	switch d.clip.mode {
	case .Draw, .Bar:
		id := fresh_id(p.clips, "clip", revision)
		name := fresh_name(p.patterns, "Pattern", "Pattern", len(p.patterns) + 1)
		return encode(struct {
			op, id, track, name: string,
			tick, length:        int,
		}{"clip.create", id, track, name, d.value, d.clip.length}), len(p.clips)
	case .Copy, .Link:
		id := fresh_id(p.clips, "clip", revision)
		return encode(struct {
			op, id, source, track: string,
			tick:                  int,
			linked:                bool,
		}{"clip.duplicate", id, p.clips[i].id, track, d.value, d.clip.mode == .Link}), len(p.clips)
	case .Move:
		if d.value == p.clips[i].tick {
			return encode(struct {
					op, id, track: string,
				}{"clip.retrack", p.clips[i].id, track}), i
		}
		return encode(struct {
				op, id, track: string,
				tick:          int,
			}{"clip.move", p.clips[i].id, track, d.value}), i
	case .Resize:
		return encode(struct {
				op, id: string,
				length: int,
			}{"clip.resize", p.clips[i].id, d.clip.length}), i
	case .None, .Open:
		return "", i
	}
	return "", i
}
