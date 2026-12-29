// Multi-instance persistent live VST3 & CLAP plug-in graph engine.
// Headless by default: instantiates any number of live instruments and effects
// across tracks and Master with ZERO native GUI windows allocated until an
// editor is explicitly opened (avoiding Windows GDI / macOS NSView handle limits).
package pluginhost

import "../audio"
import "../files"
import "../model"
import "../pluginstate"
import le "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strconv"

Slot_Status :: enum {
	Active,
	Bypassed,
	Missing,
	Error,
}

Graph_Slot :: struct {
	slot:        model.Plugin_Slot,
	track_index: int, // -1 for Master
	status:      Slot_Status,
	message:     string,
	inst:        ^Instance,
	rehearsal:   ^Rehearsal,
	latency:     int,
	tail:        int,
	pending:     [dynamic]Setting,
}

Plugin_Graph :: struct {
	rate:        int,
	max_frames:  int,
	gui_handles: int, // Always 0 for headless graph execution
	slots:       []Graph_Slot,
}

Slot_Report :: struct {
	id:             string `json:"id"`,
	track:          string `json:"track"`,
	role:           string `json:"role"`,
	format:         string `json:"format"`,
	status:         string `json:"status"`,
	latency_frames: int `json:"latency_frames"`,
	tail_frames:    int `json:"tail_frames"`,
	message:        string `json:"message,omitempty"`,
}

Graph_Report :: struct {
	ok:              bool `json:"ok"`,
	sample_rate:     int `json:"sample_rate"`,
	rendered_frames: int `json:"rendered_frames"`,
	active_slots:    int `json:"active_slots"`,
	bypassed_slots:  int `json:"bypassed_slots"`,
	missing_slots:   int `json:"missing_slots"`,
	gui_handles:     int `json:"gui_handles"`,
	peak:            f64 `json:"peak"`,
	clipped_frames:  int `json:"clipped_frames"`,
	output:          string `json:"output,omitempty"`,
	slots:           []Slot_Report `json:"slots"`,
}

@(private = "file")
parse_slot_settings :: proc(params: []model.Parameter) -> ([]Setting, string) {
	if len(params) == 0 {return nil, ""}
	out := make([]Setting, len(params))
	for p, i in params {
		id, ok := strconv.parse_u64_of_base(p.name, 10)
		if !ok || id > u64(max(u32)) {return nil, "invalid plug-in slot parameter ID"}
		out[i] = {u32(id), p.value}
	}
	return out, ""
}

@(private = "file")
slot_preset_bytes :: proc(p: ^model.Project, root, preset_id: string) -> ([]byte, string) {
	if preset_id == "" {return nil, ""}
	for pr in p.plugin_presets {
		if pr.id != preset_id {continue}
		path := fmt.aprintf("%s/presets/%s.sigstate", root, pr.id)
		return files.read(path, pluginstate.MAX_STATE_BYTES)
	}
	return nil, "unknown project preset"
}

@(private = "file")
find_midi_sound_for_track :: proc(p: ^model.Project, track_id: string) -> string {
	for clip in p.clips {
		if clip.muted || clip.track != track_id {continue}
		pi := model.index(p.patterns, clip.pattern)
		if pi < 0 {continue}
		for note in p.patterns[pi].notes {
			si := model.index(p.samples, note.sample)
			if si >= 0 && p.samples[si].kind == model.SOUND_MIDI {
				return note.sample
			}
		}
	}
	return ""
}

// Open all active Plugin_Slots in a validated project in headless audio mode.
// Missing or unavailable binaries degrade cleanly to Slot_Status.Missing
// without crashing or dropping other active plug-ins.
open_graph :: proc(
	p: ^model.Project,
	root: string,
	rate: int,
	max_frames: int = 256,
) -> (
	^Plugin_Graph,
	string,
) {
	if p == nil {return nil, "missing project"}
	if rate < audio.MIN_RATE || rate > audio.MAX_RATE {return nil, "invalid sample rate"}
	if max_frames < 1 || max_frames > BLOCK_FRAMES {return nil, "invalid block size"}

	g := new(Plugin_Graph)
	g.rate = rate
	g.max_frames = max_frames
	g.gui_handles = 0
	g.slots = make([]Graph_Slot, len(p.plugin_slots))

	for slot, i in p.plugin_slots {
		gs := &g.slots[i]
		gs.slot = slot
		gs.track_index = -1 if slot.track == "" else model.index(p.tracks, slot.track)
		if slot.bypassed {
			gs.status = .Bypassed
			continue
		}
		if slot.module_path == "" || !os.exists(slot.module_path) {
			gs.status = .Missing
			gs.message = "plug-in binary not installed or path unset"
			continue
		}
		state_bytes, serr := slot_preset_bytes(p, root, slot.preset)
		if serr != "" {
			gs.status = .Error
			gs.message = serr
			continue
		}
		src: State_Source = state_bytes if len(state_bytes) > 0 else nil
		inst, oerr := open(slot.format, slot.module_path, slot.class_id, src, live = true)
		if oerr != "" {
			gs.status = .Error
			gs.message = oerr
			continue
		}
		settings, perr := parse_slot_settings(slot.parameters)
		if perr != "" {
			close(inst)
			gs.status = .Error
			gs.message = perr
			continue
		}
		if lerr := prepare_live(inst, rate, max_frames, settings); lerr != "" {
			close(inst)
			gs.status = .Error
			gs.message = lerr
			continue
		}
		lat, tail := processor_timing(inst)
		if lat > 10 * rate {
			close(inst)
			gs.status = .Error
			gs.message = "plug-in latency exceeds 10 seconds"
			continue
		}
		gs.inst = inst
		gs.latency = lat
		gs.tail = min(tail, 10 * rate)
		gs.status = .Active
		if slot.role == "instrument" && gs.track_index >= 0 {
			if sound_id := find_midi_sound_for_track(p, slot.track); sound_id != "" {
				q := new(Rehearsal)
				events, lerr := lane_events(p, slot.track, sound_id, rate, &q.length)
				if lerr == "" {
					q.events = events
					max_id := 0
					for e in events {
						if e.midi == 0 &&
						   e.note_id < 1_000_000 {max_id = max(max_id, e.note_id + 1)}
					}
					q.held = make([]bool, max(1, max_id))
					gs.rehearsal = q
				}
			}
		}
	}
	return g, ""
}

close_graph :: proc(g: ^Plugin_Graph) {
	if g == nil {return}
	for &gs in g.slots {
		if gs.inst != nil {
			close(gs.inst)
			gs.inst = nil
		}
		delete(gs.pending)
	}
}

// Queue a live parameter update onto an active slot (delivered on the next block).
graph_set_param :: proc(g: ^Plugin_Graph, slot_id: string, param_id: u32, value: f64) -> bool {
	if g == nil {return false}
	for &gs in g.slots {
		if gs.slot.id != slot_id || gs.status != .Active || gs.inst == nil {continue}
		append(&gs.pending, Setting{id = param_id, value = value})
		return true
	}
	return false
}

// Evaluate a project Macro and push live parameter updates to every targeted plug-in slot.
graph_apply_macro :: proc(
	g: ^Plugin_Graph,
	p: ^model.Project,
	macro_id: string,
	value: f64,
) -> int {
	if g == nil || p == nil {return 0}
	mi := model.index(p.macros, macro_id)
	if mi < 0 {return 0}
	updated := 0
	for tgt in p.macros[mi].targets {
		if tgt.kind != "plugin.param" {continue}
		pid, ok := strconv.parse_u64_of_base(tgt.param, 10)
		if !ok || pid > u64(max(u32)) {continue}
		mapped := model.eval_macro_target(value, tgt)
		if graph_set_param(g, tgt.target, u32(pid), mapped) {updated += 1}
	}
	return updated
}

@(private = "file")
drain_slot_pending :: proc(gs: ^Graph_Slot) -> []Setting {
	if len(gs.pending) == 0 {return nil}
	out := make([]Setting, len(gs.pending), context.temp_allocator)
	copy(out, gs.pending[:])
	clear(&gs.pending)
	return out
}

@(private = "file")
render_instrument_slot :: proc(
	gs: ^Graph_Slot,
	clock: Position,
	total_frames: int,
	block: int,
	dest: [][2]f32,
) -> string {
	inst := gs.inst
	q := gs.rehearsal
	if inst == nil || q == nil {return ""}
	lat := gs.latency
	in_l := make([]f32, block)
	in_r := make([]f32, block)
	out_l := make([]f32, block)
	out_r := make([]f32, block)
	defer delete(in_l)
	defer delete(in_r)
	defer delete(out_l)
	defer delete(out_r)

	pos := 0
	target := total_frames + lat
	for pos < target {
		n := min(block, target - pos)
		packet: []Event
		n, packet = score_packet(q, pos, n)
		if n <= 0 {n = min(block, target - pos)}
		input: [2][]f32
		if inst.info.has_audio_input {
			for i in 0 ..< n {in_l[i] = 0; in_r[i] = 0}
			input = {in_l[:n], in_r[:n]}
		}
		output := [2][]f32{out_l[:n], out_r[:n]}
		settings := drain_slot_pending(gs)
		if !process_live_at(inst, input, output, packet, settings, pos, clock) {
			return live_error_message(inst.live_error)
		}
		for i in 0 ..< n {
			dst_idx := pos + i - lat
			if dst_idx >= 0 && dst_idx < len(dest) {
				dest[dst_idx].x += output[0][i]
				dest[dst_idx].y += output[1][i]
			}
		}
		pos += n
	}
	return ""
}

@(private = "file")
render_effect_slot :: proc(gs: ^Graph_Slot, clock: Position, buf: [][2]f32, block: int) -> string {
	inst := gs.inst
	if inst == nil || !inst.info.has_audio_input {return ""}
	lat := gs.latency
	total := len(buf)
	in_l := make([]f32, block)
	in_r := make([]f32, block)
	out_l := make([]f32, block)
	out_r := make([]f32, block)
	defer delete(in_l)
	defer delete(in_r)
	defer delete(out_l)
	defer delete(out_r)
	wet := make([][2]f32, total)
	defer delete(wet)

	pos := 0
	target := total + lat
	for pos < target {
		n := min(block, target - pos)
		for i in 0 ..< n {
			src_idx := pos + i
			if src_idx < total {
				in_l[i] = buf[src_idx].x
				in_r[i] = buf[src_idx].y
			} else {
				in_l[i] = 0
				in_r[i] = 0
			}
		}
		input := [2][]f32{in_l[:n], in_r[:n]}
		output := [2][]f32{out_l[:n], out_r[:n]}
		settings := drain_slot_pending(gs)
		if !process_live_at(inst, input, output, nil, settings, pos, clock) {
			return live_error_message(inst.live_error)
		}
		for i in 0 ..< n {
			dst_idx := pos + i - lat
			if dst_idx >= 0 && dst_idx < total {
				wet[dst_idx] = {output[0][i], output[1][i]}
			}
		}
		pos += n
	}
	copy(buf, wet)
	return ""
}

// Render a full multi-track song through all persistent live VST3/CLAP instruments
// and effects (with native dry tracks, per-track balance, master effects, and exact PDC).
render_graph :: proc(
	p: ^model.Project,
	root: string,
	rate: int,
	output_path := "",
	block: int = 128,
) -> (
	pcm: [][2]f32,
	report: Graph_Report,
	err: string,
) {
	if p == nil {return nil, {}, "missing project"}
	g, gerr := open_graph(p, root, rate, block)
	if gerr != "" {return nil, {}, gerr}
	defer close_graph(g)

	// Compile native audio plan for dry/sampler/native-FX tracks.
	base_plan, berr := audio.compile(p, root, rate)
	if berr != "" {return nil, {}, berr}

	// Determine full song length including MIDI instrument scores and effect tails.
	total_frames := max(base_plan.frames, base_plan.length)
	max_tail := 0
	for &gs in g.slots {
		if gs.status != .Active {continue}
		if gs.rehearsal != nil {
			total_frames = max(total_frames, gs.rehearsal.length + gs.tail)
		}
		max_tail = max(max_tail, gs.tail)
	}
	total_frames += max_tail
	if total_frames <= 0 {total_frames = rate / 4}
	if total_frames > rate * 600 {return nil, {}, "rendered graph exceeds 10 minutes"}

	clock := track_position(p, rate)
	clock.scheduled = true

	mix := make([][2]f32, total_frames)
	// First render base native plan into mix.
	if base_plan.frames > 0 {
		cur, perr := audio.prepare_cursor(base_plan)
		if perr != "" {delete(mix); return nil, {}, perr}
		for at := 0; at < total_frames; at += block {
			audio.process(base_plan, &cur, mix[at:min(total_frames, at + block)], false)
		}
	}

	any_solo := false
	for t in p.tracks {if t.solo {any_solo = true; break}}

	// Render each track's live plug-in instruments + live plug-in effects, apply track gain/pan, sum into mix!
	track_buf := make([][2]f32, total_frames)
	defer delete(track_buf)
	for track, ti in p.tracks {
		if track.muted || (any_solo && !track.solo) {continue}
		has_inst := false
		has_fx := false
		for &gs in g.slots {
			if gs.status == .Active && gs.track_index == ti {
				if gs.slot.role == "instrument" {has_inst = true}
				if gs.slot.role == "effect" {has_fx = true}
			}
		}
		if !has_inst && !has_fx {continue}
		for &s in track_buf {s = {}}
		for &gs in g.slots {
			if gs.status == .Active && gs.track_index == ti && gs.slot.role == "instrument" {
				if rerr := render_instrument_slot(&gs, clock, total_frames, block, track_buf);
				   rerr != "" {
					delete(mix)
					return nil, {}, rerr
				}
			}
		}
		for &gs in g.slots {
			if gs.status == .Active && gs.track_index == ti && gs.slot.role == "effect" {
				if rerr := render_effect_slot(&gs, clock, track_buf, block); rerr != "" {
					delete(mix)
					return nil, {}, rerr
				}
			}
		}
		// Apply track gain & pan balance and sum into master mix.
		gain := math.pow(10.0, track.gain_db / 20.0)
		gl := f32(gain * min(1.0, 1.0 - track.pan))
		gr := f32(gain * min(1.0, 1.0 + track.pan))
		for i in 0 ..< total_frames {
			mix[i].x += track_buf[i].x * gl
			mix[i].y += track_buf[i].y * gr
		}
	}

	// Process Master live plug-in effects in slot order.
	for &gs in g.slots {
		if gs.status == .Active && gs.track_index < 0 && gs.slot.role == "effect" {
			if rerr := render_effect_slot(&gs, clock, mix, block); rerr != "" {
				delete(mix)
				return nil, {}, rerr
			}
		}
	}

	// Measure peak, clipping, and build report.
	peak := 0.0
	clipped := 0
	for s in mix {
		m := max(abs(f64(s.x)), abs(f64(s.y)))
		if m > peak {peak = m}
		if m > 1.0 {clipped += 1}
	}
	if output_path != "" {
		wav := make([]byte, 44 + len(mix) * 4)
		defer delete(wav)
		h := audio.header(rate, 2, len(mix))
		copy(wav[:44], h[:])
		for s, i in mix {
			l := clamp(s.x, -1.0, 1.0)
			r := clamp(s.y, -1.0, 1.0)
			li := i16(math.round(l * 32767.0))
			ri := i16(math.round(r * 32767.0))
			le.unchecked_put_u16le(wav[44 + i * 4:], u16(li))
			le.unchecked_put_u16le(wav[44 + i * 4 + 2:], u16(ri))
		}
		if werr := files.publish(output_path, wav, false); werr != "" {
			delete(mix)
			return nil, {}, werr
		}
	}

	slot_reports := make([]Slot_Report, len(g.slots))
	active_n, bypass_n, missing_n := 0, 0, 0
	for &gs, i in g.slots {
		st_str := "active"
		switch gs.status {
		case .Active:
			active_n += 1
			st_str = "active"
		case .Bypassed:
			bypass_n += 1
			st_str = "bypassed"
		case .Missing:
			missing_n += 1
			st_str = "missing"
		case .Error:
			missing_n += 1
			st_str = "error"
		}
		slot_reports[i] = {
			id             = gs.slot.id,
			track          = gs.slot.track,
			role           = gs.slot.role,
			format         = gs.slot.format,
			status         = st_str,
			latency_frames = gs.latency,
			tail_frames    = gs.tail,
			message        = gs.message,
		}
	}
	report = {
		ok              = true,
		sample_rate     = rate,
		rendered_frames = total_frames,
		active_slots    = active_n,
		bypassed_slots  = bypass_n,
		missing_slots   = missing_n,
		gui_handles     = g.gui_handles,
		peak            = peak,
		clipped_frames  = clipped,
		output          = output_path,
		slots           = slot_reports,
	}
	return mix, report, ""
}
