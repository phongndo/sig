package main

import "../../src/blocks"
import "../../src/model"
import "core:fmt"
import "core:math"

@(private)
block_ink :: proc(c: ^Canvas, b: ^blocks.Block, regular: u32) -> u32 {
	if b.tone == .Accent {return c.theme.accent}
	if b.tone == .Muted {return c.theme.soft}
	return regular
}

@(private)
block_title :: proc(b: ^blocks.Block) -> string {
	if b.text != "" {return b.text}
	names := [blocks.Source]string {
		.Position  = "Position",
		.Time      = "Time",
		.Tempo     = "Tempo",
		.Project   = "Project",
		.Track     = "Track",
		.Pattern   = "Pattern",
		.Sample    = "Sample",
		.Notes     = "Notes",
		.Clips     = "Clips",
		.Revision  = "Revision",
		.TrackGain = "Gain",
		.TrackPan  = "Pan",
		.Master    = "Master",
	}
	return names[b.source]
}

@(private)
block_button :: proc(
	c: ^Canvas,
	e: ^Editor,
	a: ^Action,
	r: Box,
	b: ^blocks.Block,
	phrases: ^Maybe(bool),
) {
	if r.w < 12 || r.h < 14 {return}
	item := command_item(e, b.command, phrases^)
	// Compute the potentially expensive transform selection check at most
	// once and only if there is a visible transform command.
	if item.action.op == .Phrase {phrases^ = item.enabled}
	enabled := menu_enabled(e, item)
	hot := enabled && over(c, r)
	on := menu_checked(e, item.action)
	playing := item.action.op == .Play && transport_running(&e.rt)
	on = on || playing
	ink := block_ink(c, b, c.theme.fg)
	if on {ink = c.theme.accent}
	if !enabled {ink = c.theme.disabled}
	fill(c, r, c.theme.armed if hot && c.pressed else c.theme.hover if hot else c.theme.focus)
	if hot {a^ = item.action}
	if on {fill(c, {r.x, r.y + r.h - 2, r.w, 2}, c.theme.accent)}

	title := item.title
	glyph: Maybe(Icon)
	#partial switch item.action.op {
	case .Play:
		glyph = Icon.Pause if playing else Icon.Play
		title = "Pause" if playing else "Play"
	case .Stop:
		glyph = Icon.Stop
	case .Click:
		glyph = Icon.Metronome
	case .Record:
		glyph = Icon.Recording if on else Icon.Record
	case .Back:
		glyph = Icon.Back
	case .Loop:
		glyph = Icon.Loop; title = "Loop"
	case .Undo:
		glyph = Icon.Undo
	case .Redo:
		glyph = Icon.Redo
	}
	// The input action must always identify itself, even in custom layouts.
	if b.text != "" && item.action.op != .Record {title = b.text}
	text := Box{r.x + 7, r.y, r.w - 14, r.h}
	if i, ok := glyph.?; ok && r.w >= 20 && r.h >= 20 {
		// Budget for both Play and Pause. Changing transport state must
		// never move the glyph or leave half of a caption in a narrow row.
		if r.w < 76 {icon(c, r, i, ink); return}
		icon(c, {r.x + 3, r.y, 22, r.h}, i, ink)
		text.x += 21
		text.w -= 21
	}
	if item.shortcut != "" {
		key_w := caption_width(c, .Small, item.shortcut) + 4
		if text.w >= key_w + max(58, caption_width(c, .Body, title) + 10) {
			label(
				c,
				{text.x + text.w - key_w, r.y, key_w, r.h},
				item.shortcut,
				c.theme.soft if enabled else c.theme.disabled,
				.Small,
				true,
			)
			text.w -= key_w + 6
		}
	}
	fitted_label(c, text, title, ink, .Body)
}

@(private)
block_meter :: proc(c: ^Canvas, e: ^Editor, r: Box, b: ^blocks.Block, track: int) {
	peak := e.meters
	title := block_title(b)
	if b.source == .Track {
		if track < 0 {
			if r.h >= 14 {label(c, r, "No track", c.theme.soft)}
			return
		}
		peak = e.channels[track]
		if b.text == "" {title = e.current.project.tracks[track].name}
	}
	if r.h >= 30 {
		width := r.w
		if r.w >= 94 {
			width -= 68
			v := max(peak.x, peak.y)
			db := master_db(e) if b.source == .Master else 20 * math.log10(max(f64(v), 0.0000001))
			level_readout(
				c,
				{r.x + r.w - 66, r.y, 66, 18},
				db,
				c.theme.warn if db >= 0 else c.theme.dim,
			)
		}
		label(c, {r.x, r.y, width, 18}, title, block_ink(c, b, c.theme.dim), .Caption)
		block_meter_bars(c, {r.x, r.y + 18, r.w, r.h - 18}, peak)
	} else {block_meter_bars(c, r, peak)}
}

@(private)
block_meter_bars :: proc(c: ^Canvas, r: Box, peak: [2]f32) {
	if r.h < 4 {return}
	height := clamp((r.h - 2) / 2, 1, 8)
	start := r.y + (r.h - 2 * height - 2) / 2
	for v, i in peak {meter(c, {r.x, start + i * (height + 2), r.w, height}, v)}
}

@(private)
Block_Value :: struct {
	text:    string,
	control: Action,
	numeric: bool,
}

@(private)
block_value :: proc(e: ^Editor, source: blocks.Source, track: int) -> Block_Value {
	g, p := &e.grid, e.current.project
	switch source {
	case .Project:
		return {text = p.name}
	case .Pattern:
		if g.pattern != nil {return {text = g.pattern.name}}
	case .Sample:
		if g.row >= 0 &&
		   g.row < len(p.samples) {return {text = sample_name(p.samples[g.row].name)}}
	case .Track:
		if track >= 0 {return {text = p.tracks[track].name}}
	case .Notes:
		if g.pattern != nil {return {text = fmt.tprint(len(g.pattern.notes)), numeric = true}}
	case .Clips:
		return {text = fmt.tprint(len(p.clips)), numeric = true}
	case .Revision:
		return {text = fmt.tprint(e.current.revision), numeric = true}
	case .Position:
		t := e.tick
		bar, beat := model.bar_ticks(p.meter), model.beat_ticks(p.meter)
		return {
			text = fmt.tprintf(
				"%03d.%02d.%02d" if bar / beat >= 10 || t / bar >= 999 else "%03d . %d . %02d",
				t / bar + 1,
				t % bar / beat + 1,
				t % beat / STEP + 1,
			),
			numeric = true,
		}
	case .Time:
		ms := e.frame * 1000 / RATE
		return {
			text = fmt.tprintf(
				"%02d:%02d:%02d.%03d",
				ms / 3600000,
				ms / 60000 % 60,
				ms / 1000 % 60,
				ms % 1000,
			),
			numeric = true,
		}
	case .Tempo:
		v := e.drag.value if e.drag.action.op == .Tempo else p.tempo_milli
		return {
			fmt.tprintf("%.1f BPM", f64(v) / 1000),
			{op = .Tempo, delta = v, grip = true},
			true,
		}
	case .TrackGain, .TrackPan:
		if track < 0 {break}
		t := p.tracks[track]
		pan := source == .TrackPan
		op := Operation.Pan if pan else Operation.Fader
		v := int(math.round(t.pan * 100)) if pan else int(math.round(t.gain_db * 10))
		if e.drag.action.op == op && e.drag.row == track {v = e.drag.value}
		text := "C"
		if !pan {text = fmt.tprintf("%.1f dB", f64(v) / 10)} else if v != 0 {text = fmt.tprintf("%d %s", abs(v), "L" if v < 0 else "R")}
		return {text, {op = op, row = track, delta = v, grip = true}, true}
	case .Master:
	}
	return {}
}

@(private)
block_readout :: proc(c: ^Canvas, e: ^Editor, a: ^Action, r: Box, b: ^blocks.Block, track: int) {
	if r.h < 14 || r.w < 14 {return}
	v := block_value(e, b.source, track)
	ink := block_ink(c, b, c.theme.fg)
	box := r
	if b.kind == .Control {
		enabled := v.control.op != .None && !e.swap.active
		hot := enabled && over(c, r)
		dragging := enabled && e.drag.action.op == v.control.op && e.drag.row == v.control.row
		if hot {a^ = v.control}
		if hot || dragging {ink = c.theme.accent}
		fill(c, r, c.theme.hover if hot || dragging else c.theme.focus)
		if enabled {block_scale(c, r, v.control, ink if hot || dragging else c.theme.soft)}
		box.x += 7
		box.w -= 14
	}
	width := min(100, max(40, box.w * 2 / 5))
	if v.numeric {
		// Reserve widths by field, never by its changing contents.
		room := 89
		#partial switch b.source {
		case .TrackPan:
			room = 42
		case .Notes, .Clips:
			// Pair counts with their own labels in adjacent columns.
			room = 36
			box.w = min(box.w, width + room)
		case .Tempo, .TrackGain:
			room = 69
		case .Position:
			room = 96
		}
		width = min(width, box.w - room)
	}
	if width < 40 {width = 0}
	if width >
	   0 {label(c, {box.x, box.y, width - 4, box.h}, block_title(b), c.theme.dim, .Caption)}
	box.x += width
	box.w -= width
	if v.text == "" {label(c, box, "—", c.theme.soft, .Body, true); return}
	if v.numeric {
		font := Font.Small if b.source == .Notes || b.source == .Clips else Font.Body
		figures(c, box, v.text, ink, font)
	} else {label(c, box, v.text, ink)}
}

@(private)
block_scale :: proc(c: ^Canvas, r: Box, a: Action, ink: u32) {
	y := r.y + r.h - 2
	fill(c, {r.x, y, r.w, 2}, c.theme.rule)
	start, end := 0, 0
	#partial switch a.op {
	case .Tempo:
		end = r.w * (a.delta - 20000) / 380000
	case .Pan:
		start = r.w / 2
		end = r.w * (a.delta + 100) / 200
		fill(c, {r.x + start, y - 1, 1, 3}, ink)
	case .Fader:
		end = r.w * clamp(a.delta + 600, 0, 720) / 720
	}
	fill(c, {r.x + min(start, end), y, abs(end - start), 2}, ink)
}
