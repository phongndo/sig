// Fast bit-identical JSON encoder for Disk_State. Specializes the hot
// note and automation loops while delegating floats, unusual strings, and smaller
// entity arrays directly to core:encoding/json to prevent format drift.
package store

import "../model"
import "../session"
import "base:intrinsics"
import "core:encoding/json"
import "core:io"

MAX_ENCODE_BYTES :: 16 << 20
MAX_ENCODE_CONTAINERS :: 320_000

#assert(session.SCHEMA == 19)
#assert(intrinsics.type_struct_field_count(Disk_State) == 7)
#assert(intrinsics.type_struct_field_count(Disk_Snapshot) == 4)
#assert(intrinsics.type_struct_field_count(model.Project) == 25)
#assert(intrinsics.type_struct_field_count(model.Tempo_Point) == 3)
#assert(intrinsics.type_struct_field_count(model.Channel_Print) == 7)
#assert(intrinsics.type_struct_field_count(model.Blend) == 5)
#assert(intrinsics.type_struct_field_count(model.Frozen_Lane) == 6)
#assert(intrinsics.type_struct_field_count(model.Sample) == 6)
#assert(intrinsics.type_struct_field_count(model.Plugin_Preset) == 7)
#assert(intrinsics.type_struct_field_count(model.Automation_Lane) == 4)
#assert(intrinsics.type_struct_field_count(model.Automation_Point) == 3)
#assert(offset_of(model.Automation_Lane, track) < offset_of(model.Automation_Lane, parameter))
#assert(offset_of(model.Automation_Lane, parameter) < offset_of(model.Automation_Lane, bypassed))
#assert(offset_of(model.Automation_Lane, bypassed) < offset_of(model.Automation_Lane, points))
#assert(offset_of(model.Automation_Point, tick) < offset_of(model.Automation_Point, value))
#assert(offset_of(model.Automation_Point, value) < offset_of(model.Automation_Point, shape))
#assert(intrinsics.type_struct_field_count(model.Pattern) == 5)
#assert(intrinsics.type_struct_field_count(model.Note) == 7)
#assert(intrinsics.type_struct_field_count(model.Effect) == 6)
#assert(intrinsics.type_struct_field_count(model.Parameter) == 2)
#assert(offset_of(model.Note, id) < offset_of(model.Note, sample))
#assert(offset_of(model.Note, sample) < offset_of(model.Note, tick))
#assert(offset_of(model.Note, tick) < offset_of(model.Note, key))
#assert(offset_of(model.Note, key) < offset_of(model.Note, velocity))
#assert(offset_of(model.Note, velocity) < offset_of(model.Note, duration))

encode :: proc(disk: Disk_State) -> ([]byte, bool) {
	d := disk
	est, ok := preflight_encode(&d)
	if !ok {return nil, false}
	buf, alloc_err := make([dynamic]byte, 0, est)
	if alloc_err != nil {return nil, false}
	e := Encoder {
		buf = buf,
		ok  = true,
	}
	write_disk_state(&e, &d)
	if !e.ok {
		delete(e.buf)
		return nil, false
	}
	return e.buf[:], true
}

@(private = "file")
Encoder :: struct {
	buf: [dynamic]byte,
	ok:  bool,
}

@(private = "file")
add_cap :: proc(acc: ^int, delta, limit: int) -> bool {
	if delta < 0 || delta > limit - acc^ {return false}
	acc^ += delta
	return true
}

@(private = "file")
add_clamped :: proc(acc: ^int, delta: int) {
	if delta <= 0 {return}
	if delta >= MAX_ENCODE_BYTES - acc^ {
		acc^ = MAX_ENCODE_BYTES
	} else {
		acc^ += delta
	}
}

@(private = "file")
preflight_project :: proc(p: ^model.Project, containers, min_bytes, est: ^int) -> bool {
	// Every head and snapshot has a project object, eleven arrays and a meter object.
	if !add_cap(containers, 13, MAX_ENCODE_CONTAINERS) {return false}
	if len(p.meter_points) > 0 {
		n := len(p.meter_points)
		if n > model.MAX_METER_POINTS ||
		   !add_cap(containers, n + 1, MAX_ENCODE_CONTAINERS) {return false}
		add_clamped(est, 18 + n * 56)
	}
	if len(p.track_delays) > 0 {
		if len(p.track_delays) > model.MAX_ITEMS ||
		   !add_cap(containers, 1 + len(p.track_delays), MAX_ENCODE_CONTAINERS) {return false}
		add_clamped(est, 20 + len(p.track_delays) * 48)
	}
	if len(p.articulations) > 0 {
		if len(p.articulations) > model.MAX_ARTICULATIONS ||
		   !add_cap(containers, 1 + len(p.articulations), MAX_ENCODE_CONTAINERS) {return false}
		add_clamped(est, 20 + len(p.articulations) * 112)
	}
	if len(p.cc_fanout) > 0 {
		if len(p.cc_fanout) > model.MAX_CC_FANOUT ||
		   !add_cap(containers, 1 + len(p.cc_fanout), MAX_ENCODE_CONTAINERS) {return false}
		add_clamped(est, 16 + len(p.cc_fanout) * 32)
	}
	if len(p.macros) > 0 {
		if len(p.macros) > model.MAX_MACROS ||
		   !add_cap(containers, 1 + 2 * len(p.macros), MAX_ENCODE_CONTAINERS) {return false}
		for &m in p.macros {
			if !add_cap(containers, len(m.targets), MAX_ENCODE_CONTAINERS) {return false}
			add_clamped(est, 96 + len(m.id) + len(m.name) + len(m.track) + len(m.targets) * 128)
		}
	}
	if len(p.plugin_slots) > 0 {
		if len(p.plugin_slots) > model.MAX_PLUGIN_SLOTS ||
		   !add_cap(containers, 1 + 2 * len(p.plugin_slots), MAX_ENCODE_CONTAINERS) {return false}
		for &slot in p.plugin_slots {
			if !add_cap(containers, len(slot.parameters), MAX_ENCODE_CONTAINERS) {return false}
			add_clamped(
				est,
				160 + len(slot.module_path) + len(slot.class_id) + len(slot.parameters) * 48,
			)
		}
	}
	if len(p.track_colors) > 0 {
		if len(p.track_colors) > model.MAX_ITEMS ||
		   !add_cap(containers, 1 + len(p.track_colors), MAX_ENCODE_CONTAINERS) {return false}
		add_clamped(est, 16 + len(p.track_colors) * 48)
	}
	if len(p.track_groups) > 0 {
		if len(p.track_groups) > model.MAX_TRACK_GROUPS ||
		   !add_cap(containers, 1 + 2 * len(p.track_groups), MAX_ENCODE_CONTAINERS) {return false}
		add_clamped(est, 16 + len(p.track_groups) * 128)
	}
	if len(p.note_details) > 0 {
		if len(p.note_details) > model.MAX_NOTE_DETAILS ||
		   !add_cap(containers, 1 + len(p.note_details), MAX_ENCODE_CONTAINERS) {return false}
		add_clamped(est, 16 + len(p.note_details) * 80)
	}
	if len(p.tempo_points) > 0 {
		n := len(p.tempo_points)
		if n > model.MAX_TEMPO_POINTS || !add_cap(containers, n + 1, MAX_ENCODE_CONTAINERS) {
			return false
		}
		add_clamped(est, 18 + n * 40)
	}
	if len(p.prints) > 0 {
		if len(p.prints) > model.MAX_PRINTS ||
		   !add_cap(containers, len(p.prints) + 1, MAX_ENCODE_CONTAINERS) {return false}
		for &c in p.prints {
			add_clamped(est, 114)
			for text in ([5]string{c.track, c.preset, c.source_sha256, c.media_sha256, c.wav_sha256}) {
				if !add_cap(min_bytes, len(text), MAX_ENCODE_BYTES) {return false}
				add_clamped(est, len(text))
			}
		}
	}
	if len(p.blends) > model.MAX_BLENDS ||
	   !add_cap(containers, len(p.blends), MAX_ENCODE_CONTAINERS) {return false}
	for &b in p.blends {
		if !add_cap(min_bytes, len(b.from), MAX_ENCODE_BYTES) ||
		   !add_cap(min_bytes, len(b.to), MAX_ENCODE_BYTES) {return false}
		add_clamped(est, 100 + len(b.from) + len(b.to))
	}
	if len(p.freezes) > model.MAX_FREEZES {return false}
	if !add_cap(containers, len(p.freezes), MAX_ENCODE_CONTAINERS) {return false}
	for &f in p.freezes {
		add_clamped(est, 92)
		for text in ([4]string{f.track, f.sample, f.source_sha256, f.wav_sha256}) {
			if !add_cap(min_bytes, len(text), MAX_ENCODE_BYTES) {return false}
			add_clamped(est, len(text))
		}
	}
	if len(p.plugin_presets) > model.MAX_PLUGIN_PRESETS {return false}
	if !add_cap(containers, len(p.plugin_presets), MAX_ENCODE_CONTAINERS) {return false}
	for &preset in p.plugin_presets {
		chars := 0
		fields := [?]string {
			preset.id,
			preset.name,
			preset.track,
			preset.format,
			preset.class_id,
			preset.sha256,
		}
		for text in fields {
			if !add_cap(min_bytes, len(text), MAX_ENCODE_BYTES) {return false}
			chars += len(text)
		}
		add_clamped(est, 96 + chars)
	}
	// Each lane owns a points array. History stores the full lane.
	if !automation_fits(p.automation) {return false}
	if !add_cap(containers, 2 * len(p.automation), MAX_ENCODE_CONTAINERS) {return false}
	for &lane in p.automation {
		if !add_cap(containers, len(lane.points), MAX_ENCODE_CONTAINERS) {return false}
		if !add_cap(min_bytes, len(lane.track), MAX_ENCODE_BYTES) {return false}
		if !add_cap(min_bytes, len(lane.parameter), MAX_ENCODE_BYTES) {return false}
		for point in lane.points {
			if !add_cap(min_bytes, len(point.shape), MAX_ENCODE_BYTES) {return false}
		}
		add_clamped(est, 64 + len(lane.track) + len(lane.parameter) + len(lane.points) * 64)
	}
	if !add_cap(containers, len(p.audio_clips), MAX_ENCODE_CONTAINERS) {return false}
	add_clamped(est, len(p.audio_clips) * 240)
	if !add_cap(containers, len(p.tracks), MAX_ENCODE_CONTAINERS) {return false}
	// Schema 14 writes a channel even on unassigned tracks.
	add_clamped(est, len(p.tracks) * 32)
	if !add_cap(containers, len(p.clips), MAX_ENCODE_CONTAINERS) {return false}
	if !add_cap(containers, len(p.samples), MAX_ENCODE_CONTAINERS) {return false}
	for &s in p.samples {
		if !add_cap(min_bytes, len(s.kind), MAX_ENCODE_BYTES) {return false}
		if s.kind != "" {add_clamped(est, 10 + len(s.kind))}
		if !add_cap(min_bytes, len(s.preset), MAX_ENCODE_BYTES) {return false}
		if s.preset != "" {add_clamped(est, 12 + len(s.preset))}
	}
	if !add_cap(containers, len(p.routes), MAX_ENCODE_CONTAINERS) {return false}
	// Each effect and pattern also owns a parameters or notes array.
	if !add_cap(containers, len(p.effects), MAX_ENCODE_CONTAINERS) {return false}
	if !add_cap(containers, len(p.effects), MAX_ENCODE_CONTAINERS) {return false}
	if !add_cap(containers, len(p.patterns), MAX_ENCODE_CONTAINERS) {return false}
	if !add_cap(containers, len(p.patterns), MAX_ENCODE_CONTAINERS) {return false}
	if !add_cap(min_bytes, len(p.name), MAX_ENCODE_BYTES) {return false}
	add_clamped(
		est,
		128 + len(p.name) + (len(p.tracks) + len(p.clips) + len(p.samples) + len(p.routes)) * 96,
	)
	for &fx in p.effects {
		if !add_cap(containers, len(fx.parameters), MAX_ENCODE_CONTAINERS) {return false}
		if !add_cap(min_bytes, len(fx.id), MAX_ENCODE_BYTES) {return false}
		if !add_cap(min_bytes, len(fx.track), MAX_ENCODE_BYTES) {return false}
		if !add_cap(min_bytes, len(fx.kind), MAX_ENCODE_BYTES) {return false}
		if !add_cap(min_bytes, len(fx.asset), MAX_ENCODE_BYTES) {return false}
		for &param in fx.parameters {
			if !add_cap(min_bytes, len(param.name), MAX_ENCODE_BYTES) {return false}
		}
		add_clamped(
			est,
			128 +
			len(fx.id) +
			len(fx.track) +
			len(fx.kind) +
			len(fx.asset) +
			len(fx.parameters) * 48,
		)
	}
	events := 0
	for &pat in p.patterns {
		if len(pat.expression) > 0 {
			if !add_cap(&events, len(pat.expression), model.MAX_EXPRESSION_EVENTS) {return false}
			if !add_cap(containers, 1 + len(pat.expression), MAX_ENCODE_CONTAINERS) {return false}
			for &event in pat.expression {
				for text in ([3]string{event.id, event.kind, event.phase}) {
					if !add_cap(min_bytes, len(text), MAX_ENCODE_BYTES) {return false}
				}
			}
			add_clamped(est, 16 + len(pat.expression) * 84)
		}
		if !add_cap(containers, len(pat.notes), MAX_ENCODE_CONTAINERS) {return false}
		if !add_cap(min_bytes, len(pat.id), MAX_ENCODE_BYTES) {return false}
		if !add_cap(min_bytes, len(pat.name), MAX_ENCODE_BYTES) {return false}
		add_clamped(est, 64 + len(pat.id) + len(pat.name) + len(pat.notes) * 96)
	}
	return true
}

@(private = "file")
preflight_encode :: proc(d: ^Disk_State) -> (int, bool) {
	containers := 3 // State object and both history arrays.
	min_bytes := 0
	if !add_cap(&min_bytes, len(d.origin), MAX_ENCODE_BYTES) {return 0, false}
	if !add_cap(&min_bytes, len(d.request_id), MAX_ENCODE_BYTES) {return 0, false}
	est := 256 + len(d.origin) + len(d.request_id)
	if !preflight_project(&d.project, &containers, &min_bytes, &est) {return 0, false}
	for stack in ([2][]Disk_Snapshot{d.undo, d.redo}) {
		// Each snapshot contributes its own object and reuse array.
		if !add_cap(&containers, len(stack), MAX_ENCODE_CONTAINERS) {return 0, false}
		if !add_cap(&containers, len(stack), MAX_ENCODE_CONTAINERS) {return 0, false}
		for &snap in stack {
			if !add_cap(&containers, len(snap.reuse), MAX_ENCODE_CONTAINERS) {return 0, false}
			if !add_cap(&min_bytes, len(snap.origin), MAX_ENCODE_BYTES) {return 0, false}
			if !add_cap(&min_bytes, len(snap.request_id), MAX_ENCODE_BYTES) {return 0, false}
			add_clamped(&est, 96 + len(snap.origin) + len(snap.request_id) + len(snap.reuse) * 64)
			if !preflight_project(&snap.project, &containers, &min_bytes, &est) {return 0, false}
		}
	}
	return min(est, MAX_ENCODE_BYTES), true
}

@(private = "file")
reserve_more :: proc(e: ^Encoder, extra: int) -> bool {
	if !e.ok {return false}
	if extra < 0 || extra > MAX_ENCODE_BYTES - len(e.buf) {
		e.ok = false
		return false
	}
	needed := len(e.buf) + extra
	if needed > cap(e.buf) {
		next_cap := min(MAX_ENCODE_BYTES, max(needed, cap(e.buf) * 2))
		if non_zero_reserve(&e.buf, next_cap) != nil {
			e.ok = false
			return false
		}
	}
	return true
}

@(private = "file")
write_bytes :: proc(e: ^Encoder, p: []byte) -> bool {
	if !reserve_more(e, len(p)) {return false}
	if len(p) > 0 {
		_, err := append(&e.buf, ..p)
		if err != nil {
			e.ok = false
			return false
		}
	}
	return true
}

@(private = "file")
write_raw :: proc(e: ^Encoder, s: string) {
	write_bytes(e, transmute([]byte)s)
}

@(private = "file")
write_byte :: proc(e: ^Encoder, c: byte) {
	if !reserve_more(e, 1) {return}
	if _, err := append(&e.buf, c); err != nil {e.ok = false}
}

@(private = "file")
bounded_stream_proc :: proc(
	stream_data: rawptr,
	mode: io.Stream_Mode,
	p: []byte,
	offset: i64,
	whence: io.Seek_From,
) -> (
	n: i64,
	err: io.Error,
) {
	e := (^Encoder)(stream_data)
	#partial switch mode {
	case .Write:
		if !write_bytes(e, p) {return 0, .Short_Write}
		return i64(len(p)), nil
	case .Query:
		return io.query_utility({.Write, .Query})
	}
	return 0, .Unsupported
}

@(private = "file")
encoder_writer :: proc(e: ^Encoder) -> io.Writer {
	return io.to_writer(io.Stream{procedure = bounded_stream_proc, data = e})
}

@(private = "file")
write_json :: proc(e: ^Encoder, v: any) {
	if !e.ok {return}
	if json.marshal_to_writer(encoder_writer(e), v, {}) != nil {
		e.ok = false
	}
}

@(private = "file")
is_plain_ascii :: proc(s: string) -> bool {
	for i in 0 ..< len(s) {
		c := s[i]
		if c < 0x20 || c >= 0x7f || c == '"' || c == '\\' {return false}
	}
	return true
}

@(private = "file")
write_str :: proc(e: ^Encoder, s: string) {
	if !e.ok {return}
	if is_plain_ascii(s) {
		if !reserve_more(e, len(s) + 2) {return}
		append(&e.buf, '"')
		if len(s) > 0 {append(&e.buf, ..transmute([]byte)s)}
		append(&e.buf, '"')
		return
	}
	if json.write_quoted_json_string(encoder_writer(e), s) != nil {
		e.ok = false
	}
}

@(private = "file")
format_int :: proc(dst: []byte, v: int) -> int {
	tmp: [24]byte
	i := len(tmp)
	neg := v < 0
	u := u64(0) - u64(v) if neg else u64(v)
	for {
		i -= 1
		tmp[i] = byte('0' + u % 10)
		u /= 10
		if u == 0 {break}
	}
	if neg {
		i -= 1
		tmp[i] = '-'
	}
	return copy(dst, tmp[i:])
}

@(private = "file")
write_int :: proc(e: ^Encoder, v: int) {
	if !e.ok {return}
	tmp: [24]byte
	n := format_int(tmp[:], v)
	write_bytes(e, tmp[:n])
}

@(private = "file")
write_disk_state :: proc(e: ^Encoder, d: ^Disk_State) {
	write_raw(e, `{"schema":`)
	write_int(e, d.schema)
	write_raw(e, `,"revision":`)
	write_int(e, d.revision)
	write_raw(e, `,"project":`)
	write_project(e, &d.project)
	write_raw(e, `,"undo":`)
	write_snapshots(e, d.undo)
	write_raw(e, `,"redo":`)
	write_snapshots(e, d.redo)
	write_raw(e, `,"origin":`)
	write_str(e, d.origin)
	write_raw(e, `,"request_id":`)
	write_str(e, d.request_id)
	write_byte(e, '}')
}

@(private = "file")
write_snapshots :: proc(e: ^Encoder, stack: []Disk_Snapshot) {
	write_byte(e, '[')
	for &snap, i in stack {
		if i > 0 {write_byte(e, ',')}
		write_raw(e, `{"project":`)
		write_project(e, &snap.project)
		write_raw(e, `,"origin":`)
		write_str(e, snap.origin)
		write_raw(e, `,"request_id":`)
		write_str(e, snap.request_id)
		write_raw(e, `,"reuse":`)
		write_json(e, snap.reuse)
		write_byte(e, '}')
		if !e.ok {return}
	}
	write_byte(e, ']')
}

@(private = "file")
write_project :: proc(e: ^Encoder, p: ^model.Project) {
	write_raw(e, `{"name":`)
	write_str(e, p.name)
	write_raw(e, `,"tempo_milli":`)
	write_int(e, p.tempo_milli)
	write_raw(e, `,"tracks":`)
	write_json(e, p.tracks)
	write_raw(e, `,"patterns":[`)
	for &pat, i in p.patterns {
		if i > 0 {write_byte(e, ',')}
		write_raw(e, `{"id":`)
		write_str(e, pat.id)
		write_raw(e, `,"name":`)
		write_str(e, pat.name)
		write_raw(e, `,"length":`)
		write_int(e, pat.length)
		write_raw(e, `,"notes":`)
		write_notes(e, pat.notes)
		if len(pat.expression) > 0 {
			write_raw(e, `,"expression":`)
			write_json(e, pat.expression)
		}
		write_byte(e, '}')
		if !e.ok {return}
	}
	write_raw(e, `],"clips":`)
	write_json(e, p.clips)
	write_raw(e, `,"samples":`)
	write_json(e, p.samples)
	write_raw(e, `,"routes":`)
	write_json(e, p.routes)
	write_raw(e, `,"effects":`)
	write_json(e, p.effects)
	write_raw(e, `,"audio_clips":`)
	write_json(e, p.audio_clips)
	write_raw(e, `,"meter":`)
	write_json(e, p.meter)
	write_raw(e, `,"automation":`)
	write_automation(e, p.automation)
	write_raw(e, `,"plugin_presets":`)
	write_json(e, p.plugin_presets)
	write_raw(e, `,"freezes":`)
	write_json(e, p.freezes)
	write_raw(e, `,"blends":`)
	write_json(e, p.blends)
	if len(p.prints) > 0 {write_raw(e, `,"prints":`); write_json(e, p.prints)}
	if len(p.tempo_points) > 0 {
		write_raw(e, `,"tempo_points":[`)
		for point, i in p.tempo_points {
			if i > 0 {write_raw(e, ",")}
			write_raw(e, `{"tick":`)
			write_int(e, point.tick)
			write_raw(e, `,"tempo_milli":`)
			write_int(e, point.tempo_milli)
			write_raw(e, "}")
		}
		write_raw(e, "]")
	}
	if len(p.meter_points) > 0 {
		write_raw(e, `,"meter_points":[`)
		for point, i in p.meter_points {
			if i > 0 {write_raw(e, ",")}
			write_raw(e, `{"tick":`)
			write_int(e, point.tick)
			write_raw(e, `,"numerator":`)
			write_int(e, point.numerator)
			write_raw(e, `,"denominator":`)
			write_int(e, point.denominator)
			write_raw(e, "}")
		}
		write_raw(e, "]")
	}
	if len(p.track_delays) > 0 {write_raw(e, `,"track_delays":`); write_json(e, p.track_delays)}
	if len(p.articulations) > 0 {write_raw(e, `,"articulations":`); write_json(e, p.articulations)}
	if len(p.cc_fanout) > 0 {write_raw(e, `,"cc_fanout":`); write_json(e, p.cc_fanout)}
	if len(p.macros) > 0 {write_raw(e, `,"macros":`); write_json(e, p.macros)}
	if len(p.plugin_slots) > 0 {write_raw(e, `,"plugin_slots":`); write_json(e, p.plugin_slots)}
	if len(p.track_colors) > 0 {write_raw(e, `,"track_colors":`); write_json(e, p.track_colors)}
	if len(p.track_groups) > 0 {write_raw(e, `,"track_groups":`); write_json(e, p.track_groups)}
	if len(p.note_details) > 0 {write_raw(e, `,"note_details":`); write_json(e, p.note_details)}
	write_byte(e, '}')
}

@(private = "file")
write_notes :: proc(e: ^Encoder, notes: []model.Note) {
	write_byte(e, '[')
	buf: [448]byte
	for &n, i in notes {
		if len(n.id) <= 64 &&
		   len(n.sample) <= 64 &&
		   len(n.articulation) <= 64 &&
		   is_plain_ascii(n.id) &&
		   is_plain_ascii(n.sample) &&
		   is_plain_ascii(n.articulation) {
			pos := 0
			if i > 0 {buf[pos] = ','; pos += 1}
			pos += copy(buf[pos:], `{"id":"`)
			pos += copy(buf[pos:], n.id)
			pos += copy(buf[pos:], `","sample":"`)
			pos += copy(buf[pos:], n.sample)
			pos += copy(buf[pos:], `","tick":`)
			pos += format_int(buf[pos:], n.tick)
			pos += copy(buf[pos:], `,"key":`)
			pos += format_int(buf[pos:], n.key)
			pos += copy(buf[pos:], `,"velocity":`)
			pos += format_int(buf[pos:], n.velocity)
			pos += copy(buf[pos:], `,"duration":`)
			pos += format_int(buf[pos:], n.duration)
			if n.articulation != "" {
				pos += copy(buf[pos:], `,"articulation":"`)
				pos += copy(buf[pos:], n.articulation)
				buf[pos] = '"'
				pos += 1
			}
			buf[pos] = '}'
			pos += 1
			if !write_bytes(e, buf[:pos]) {return}
		} else {
			if i > 0 {write_byte(e, ',')}
			write_raw(e, `{"id":`)
			write_str(e, n.id)
			write_raw(e, `,"sample":`)
			write_str(e, n.sample)
			write_raw(e, `,"tick":`)
			write_int(e, n.tick)
			write_raw(e, `,"key":`)
			write_int(e, n.key)
			write_raw(e, `,"velocity":`)
			write_int(e, n.velocity)
			write_raw(e, `,"duration":`)
			write_int(e, n.duration)
			if n.articulation != "" {
				write_raw(e, `,"articulation":`)
				write_str(e, n.articulation)
			}
			write_byte(e, '}')
			if !e.ok {return}
		}
	}
	write_byte(e, ']')
}

// A full history can hold 69,632 points. Keep reflection off the field
// names and tick values, while leaving float formatting to core:encoding/json.
@(private = "file")
write_automation :: proc(e: ^Encoder, lanes: []model.Automation_Lane) {
	write_byte(e, '[')
	for &lane, i in lanes {
		if i > 0 {write_byte(e, ',')}
		write_raw(e, `{"track":`)
		write_str(e, lane.track)
		write_raw(e, `,"parameter":`)
		write_str(e, lane.parameter)
		write_raw(e, `,"bypassed":`)
		write_raw(e, "true" if lane.bypassed else "false")
		write_raw(e, `,"points":[`)
		for &point, j in lane.points {
			if j > 0 {write_byte(e, ',')}
			write_raw(e, `{"tick":`)
			write_int(e, point.tick)
			write_raw(e, `,"value":`)
			write_json(e, point.value)
			write_raw(e, `,"shape":`)
			write_str(e, point.shape)
			write_byte(e, '}')
			if !e.ok {return}
		}
		write_raw(e, `]}`)
	}
	write_byte(e, ']')
}
