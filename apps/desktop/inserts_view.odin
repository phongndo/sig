package main

import "../../src/audio"
import "../../src/model"
import "core:fmt"
import "core:math"

@(private)
mix_button :: proc(op: Mix_Op, row := 0, col := 0) -> Action {
	return {op = .MixAction, delta = int(op), row = row, col = col}
}

@(private)
mix_title :: proc(p: ^model.Project, fx: ^model.Effect) -> string {
	switch fx.kind {
	case "compressor":
		return "Compressor"
	case "limiter":
		return "Limiter"
	case "eq":
		return "EQ"
	case "custom_dsp":
		return "Custom DSP"
	case "convolver":
		switch fx.asset {
		case ":studio":
			return "Studio"
		case ":hall":
			return "Hall"
		case ":plate":
			return "Plate"
		}
		if i := model.index(p.samples, fx.asset); i >= 0 {return p.samples[i].name}
	}
	return "Convolver"
}

@(private)
mix_header :: proc(c: ^Canvas, e: ^Editor, b: Box, ch: ^Mixer_Channel, a: ^Action) {
	p := e.current.project
	color := project_track_color(c, p, ch.row) if ch.row >= 0 else c.theme.accent
	fill(c, b, c.theme.focus)
	fill(c, {b.x, b.y, b.w, 2}, color)
	if ch.row >=
	   0 {label(c, {b.x + 10, b.y, 22, b.h}, fmt.tprintf("%02d", ch.row + 1), color, .Caption)}
	x := b.x + 34 if ch.row >= 0 else b.x + 10
	right := b.x + b.w - 5
	if !e.mix.wide {
		right -= 26
		if tool(c, {right, b.y + 4, 26, 26}, .Close) {a^ = mix_button(.Close)}
	}
	row := ch.row if ch.row >= 0 else len(p.tracks)
	if tool(
		c,
		{right - 52, b.y + 4, 26, 26},
		.Left,
		false,
		row > 0,
	) {a^ = mix_button(.Inspect, row - 1)}
	if tool(c, {right - 26, b.y + 4, 26, 26}, .Right, false, row < len(p.tracks)) {
		a^ = mix_button(.Inspect, row + 1 if row + 1 < len(p.tracks) else -1)
	}
	fitted_label(c, {x, b.y, right - x - 56, b.h}, ch.name, c.theme.fg, .Bold)
}

@(private)
mix_section :: proc(c: ^Canvas, b: Box, title: string) {
	label(c, {b.x + 6, b.y, b.w - 10, b.h}, title, c.theme.dim, .Small)
}

@(private)
mix_channel_view :: proc(c: ^Canvas, e: ^Editor, b: Box, ch: ^Mixer_Channel, a: ^Action) {
	p := e.current.project
	m := &e.mix
	row := clamp((b.h - 54) / 6, 23, 35)
	right := b.x + b.w
	enabled := ch.count < model.MAX_TRACK_EFFECTS && len(p.effects) < model.MAX_EFFECTS
	mix_section(
		c,
		{b.x, b.y, b.w, 24},
		"INSERTS   ·   PRE-FADER" if ch.row >= 0 && b.w >= 288 else "INSERTS",
	)
	if ch.row >= 0 {
		w := min(154, b.w - 64)
		source_summary(c, e, {right - w, b.y, w, 23}, ch, a)
	} else {
		label(c, {right - 110, b.y, 104, 24}, "POST-MIX", c.theme.soft, .Small, true)
	}
	y := b.y + 24
	visible_slots := clamp(ch.count + 1, 4, min(6, model.MAX_TRACK_EFFECTS))
	for i in 0 ..< visible_slots {
		box := Box{b.x, y, b.w, row - 1}
		fill(c, box, c.theme.strip)
		if i < ch.count {
			index := ch.stages[i]
			fx := &p.effects[index]
			if tool(
				c,
				{b.x, y, 28, row - 1},
				.Power,
				!fx.bypassed,
			) {a^ = mix_button(.Power, index)}
			open := Box{b.x + 30, y, b.w - 112, row - 1}
			if m.keyboard && m.field == i {fill(c, {b.x, y, 2, row - 1}, c.theme.accent)}
			if over(c, open) {
				fill(c, open, c.theme.focus)
				a^ = mix_button(.Open, index)
			}
			title := mix_title(p, fx)
			if fx.kind == "convolver" {title = fmt.tprintf("Convolver   /   %s", title)}
			label(
				c,
				{open.x + 4, y, open.w - 30, row - 1},
				title,
				c.theme.soft if fx.bypassed else c.theme.fg,
				.Body,
			)
			icon(c, {open.x + open.w - 24, y, 24, row - 1}, .Gear, c.theme.dim)
			if tool(
				c,
				{right - 78, y, 26, row - 1},
				.Left,
				false,
				i > 0,
			) {a^ = mix_button(.Move, index, i - 1)}
			if tool(
				c,
				{right - 52, y, 26, row - 1},
				.Right,
				false,
				i + 1 < ch.count,
			) {a^ = mix_button(.Move, index, i + 1)}
			if tool(c, {right - 26, y, 26, row - 1}, .Trash) {a^ = mix_button(.Remove, index)}
		} else if i == ch.count && enabled {
			if action_button(
				c,
				box,
				.Plus,
				"Add insert",
			) {a^ = mix_button(.Page, int(Mixer_Page.Add))}
		} else {
			label(c, {b.x, y, 30, row - 1}, fmt.tprintf("%02d", i + 1), c.theme.soft, .Small, true)
			fill(c, {b.x + 34, y + row / 2, b.w - 46, 1}, c.theme.rule)
		}
		y += row
	}
	// Render persistent live VST3/CLAP Plugin_Slots owned by this channel.
	for sl, si in p.plugin_slots {
		if sl.track != ch.id {continue}
		if y + row > b.y + b.h - 90 {break}
		sbox := Box{b.x, y, b.w, row - 1}
		fill(c, sbox, c.theme.strip)
		if tool(c, {b.x, y, 28, row - 1}, .Power, !sl.bypassed) {a^ = mix_button(.Slot_Bypass, si)}
		tag := "CLAP" if sl.format == "clap" else "VST3"
		open_b := Box{b.x + 30, y, b.w - 86, row - 1}
		if over(c, open_b) {fill(c, open_b, c.theme.focus); a^ = mix_button(.Slot_Open_GUI, si)}
		fitted_label(
			c,
			{open_b.x + 4, y, open_b.w - 30, row - 1},
			fmt.tprintf("%s · %s", tag, sl.name),
			c.theme.soft if sl.bypassed else c.theme.accent,
			.Body,
		)
		gui_b := Box{right - 54, y + 2, 26, row - 5}
		if over(c, gui_b) {fill(c, gui_b, c.theme.hover); a^ = mix_button(.Slot_Open_GUI, si)}
		label(c, gui_b, "UI", c.theme.dim, .Small, true)
		if tool(c, {right - 26, y, 26, row - 1}, .Trash) {a^ = mix_button(.Slot_Remove, si)}
		y += row
	}
	if ch.row < 0 {
		m.count, m.rows = 0, 0
		mix_section(c, {b.x, y + 4, b.w, 24}, "OUTPUT")
		label(c, {b.x + 6, y + 29, b.w - 156, row}, "Stereo master", c.theme.dim)
		if action_button(
			c,
			{right - 145, y + 29, 145, row},
			.Mix,
			"Loudness",
		) {a^ = measure_button(.Inspect)}
		return
	}
	// Destination and send controls stay pinned as inserts are added.
	y += 4
	main := Box{b.x, y, b.w - 84, row}
	if over(c, main) {fill(c, main, c.theme.focus); a^ = mix_button(.Page, int(Mixer_Page.Output))}
	icon(c, {b.x + 1, y, 26, row}, .Route, c.theme.dim)
	label(c, {b.x + 29, y, 45, row}, "Out", c.theme.dim, .Caption)
	fitted_label(
		c,
		{b.x + 68, y, main.w - 96, row},
		p.tracks[ch.output].name if ch.output >= 0 else "Master",
		c.theme.fg,
		.Bold,
	)
	icon(c, {b.x + main.w - 26, y, 24, row}, .Down, c.theme.dim)
	mix_control(c, e, {right - 82, y, 82, row}, "", .Output_Level, ch.row, 0, a)
	y += row
	// Native per-track negative/positive delay (-500..+500 ms) + Macros/Rack button.
	macro_btn_w := min(104, max(76, b.w / 3))
	mix_control(
		c,
		e,
		{b.x, y + 1, b.w - macro_btn_w - 4, row - 1},
		"Delay",
		.Track_Delay,
		ch.row,
		0,
		a,
	)
	mb := Box{right - macro_btn_w, y + 1, macro_btn_w, row - 1}
	mhot := over(c, mb)
	frame_box(
		c,
		mb,
		c.theme.hover if mhot else c.theme.strip,
		c.theme.accent if mhot else c.theme.rule,
	)
	label(c, mb, "Macros / Rack", c.theme.accent if mhot else c.theme.fg, .Small, true)
	if mhot {a^ = mix_button(.Page, int(Mixer_Page.Macros))}
	y += row
	fill(c, {b.x, y, b.w, 1}, c.theme.rule)
	mix_section(c, {b.x, y + 1, b.w, 24}, "SENDS")
	r := mixer_rows(m, {b.x, y + 26, b.w, b.y + b.h - y - 26}, row, ch.send_count)
	if tool(
		c,
		{right - 26, y, 26, 24},
		.Plus,
		false,
		len(p.tracks) > ch.send_count + 1 + (1 if ch.output >= 0 else 0),
	) {a^ = mix_button(.Page, int(Mixer_Page.Send))}
	if r.v == nil {return}
	d := rows_begin(c, r)
	for i in d.first ..< d.end {
		top := d.y + (i - d.first) * row
		idx := ch.sends[i]
		dst := model.index(p.tracks, p.routes[idx].destination)
		if dst < 0 {continue}
		mix_control(
			c,
			e,
			{b.x, top, d.w - 28, row - 1},
			p.tracks[dst].name,
			.Send_Level,
			idx,
			0,
			a,
		)
		if tool(c, {b.x + d.w - 26, top, 26, row - 1}, .Trash) {a^ = mix_button(.Remove_Send, idx)}
	}
	rows_end(c, r, d)
	mixer_list_pager(c, m, r, {right - 85, y, 26, 24}, a)
}

@(private)
mix_inspector :: proc(c: ^Canvas, e: ^Editor, panel: Box, ch: ^Mixer_Channel, a: ^Action) {
	fill(c, panel, c.theme.panel)
	fill(c, {panel.x, panel.y, 1, panel.h}, c.theme.keyline)
	mix_header(c, e, {panel.x, panel.y, panel.w, 34}, ch, a)
	b := Box{panel.x + 5, panel.y + 35, panel.w - 10, panel.h - 38}
	m := &e.mix
	index := mix_stage(e, ch)
	if m.page == .Effect && index < 0 || ch.row < 0 && (m.page == .Output || m.page == .Send) {
		mix_page(m, .Channel)
	}
	if m.page == .Source && ch.row < 0 {mix_page(m, .Channel)}
	if m.page == .Loudness && ch.row >= 0 {mix_page(m, .Channel)}
	if m.page == .Channel {
		mix_channel_view(c, e, b, ch, a)
		return
	}
	if tool(c, {b.x, b.y, 28, 30}, .Left) {
		back := Mixer_Page.Effect if (m.page == .Impulse && index >= 0) else Mixer_Page.Channel
		a^ = mix_button(.Page, int(back))
	}
	body := Box{b.x, b.y + 34, b.w, b.h - 34}
	if m.page == .Source {source_panel(c, e, b, body, ch, a); return}
	if m.page == .Loudness {measurement_panel(c, e, b, body, a); return}
	if m.page == .Macros {
		label(c, {b.x + 32, b.y, b.w - 40, 30}, "Macros & Track Rack", c.theme.fg, .Bold)
		mix_macros_panel(c, e, body, ch, a)
		return
	}
	if m.page == .Plugins {
		label(c, {b.x + 32, b.y, b.w - 40, 30}, "Add VST3 / CLAP Slot", c.theme.fg, .Bold)
		mix_plugins_picker(c, e, body, ch, a)
		return
	}
	p := e.current.project
	title: string
	#partial switch m.page {
	case .Effect:
		fx := &p.effects[index]
		title = mix_title(p, fx)
		if fx.kind == "convolver" {title = fmt.tprintf("Convolver   /   %s", title)}
		if tool(
			c,
			{b.x + b.w - 28, b.y, 28, 30},
			.Power,
			!fx.bypassed,
		) {a^ = mix_button(.Power, index)}
		mix_effect_view(c, e, body, index, a)
	case .Add:
		title = "Add insert"
	case .Impulse:
		title = "Project impulse"
	case .Output:
		title = "Outputs"
		enabled := len(p.tracks) < model.MAX_ITEMS && len(p.routes) < model.MAX_ROUTES
		box := Box{b.x + b.w - 164, b.y + 2, 104, 26}
		hot := over(c, box) && enabled
		frame_box(
			c,
			box,
			c.theme.focus if hot else c.theme.strip,
			c.theme.accent if hot else c.theme.rule,
		)
		ink := c.theme.accent if enabled else c.theme.disabled
		icon(c, {box.x + 3, box.y, 24, box.h}, .Plus, ink)
		label(c, {box.x + 28, box.y, box.w - 30, box.h}, "New bus", ink, .Caption)
		if hot {a^ = mix_button(.New_Bus)}
	case .Send:
		title = "Add post-fader send"
	}
	label(
		c,
		{b.x + 32, b.y, b.w - (200 if m.page == .Output else 110), 30},
		title,
		c.theme.fg,
		.Bold,
	)
	if m.page != .Effect {mix_choices(c, e, body, ch, a)}
}

@(private)
mix_field_name :: proc(name: string) -> string {
	switch name {
	case "threshold_db":
		return "Threshold"
	case "ratio":
		return "Ratio"
	case "attack_ms":
		return "Attack"
	case "release_ms":
		return "Release"
	case "knee_db":
		return "Knee"
	case "makeup_db":
		return "Makeup"
	case "detector_hp":
		return "Filter HP"
	case "mix":
		return "Mix"
	case "wet":
		return "Wet"
	case "gain_db":
		return "Gain"
	case "pre_delay_ms":
		return "Pre-delay"
	case "ir_start":
		return "IR Start"
	case "ir_end":
		return "IR End"
	case "fade_in_ms":
		return "Fade in"
	case "fade_out_ms":
		return "Fade out"
	case "reverse":
		return "Reverse"
	case "high_pass_hz":
		return "HP Filter"
	case "band1_freq":
		return "Low Freq"
	case "band1_gain":
		return "Low Gain"
	case "band2_freq":
		return "Lo-Mid Freq"
	case "band2_gain":
		return "Lo-Mid Gain"
	case "band2_q":
		return "Lo-Mid Q"
	case "band3_freq":
		return "Hi-Mid Freq"
	case "band3_gain":
		return "Hi-Mid Gain"
	case "band3_q":
		return "Hi-Mid Q"
	case "band4_freq":
		return "High Freq"
	case "band4_gain":
		return "High Gain"
	case "output_db":
		return "Output"
	case "ceiling_db":
		return "Ceiling"
	case "drive_db":
		return "Drive"
	case "lookahead_ms":
		return "Lookahead"
	case "true_peak":
		return "True peak"
	case "drive":
		return "Drive"
	case "bias":
		return "Bias"
	case "fold":
		return "Wavefold"
	case "crush":
		return "Crush"
	case "bits":
		return "Bits"
	case "width":
		return "Width"
	case "tone_hz":
		return "Tone"
	}
	return name
}

@(private)
mix_value_text :: proc(info: model.Parameter_Info, value: f64) -> string {
	switch info.unit {
	case "bool":
		return "On" if value > 0 else "Off"
	case "0..1":
		return fmt.tprintf("%.0f %%", value * 100)
	case "0..2":
		return fmt.tprintf("%.0f %%", value * 100)
	case "-1..1":
		return fmt.tprintf("%+.2f", value)
	case "x":
		return fmt.tprintf("%.1fx", value)
	case "bits":
		return fmt.tprintf("%.0f bit", value)
	case "Hz":
		return "Off" if value == 0 else fmt.tprintf("%.0f Hz", value)
	case ":1":
		return fmt.tprintf("%.1f : 1", value)
	case "Q":
		return fmt.tprintf("Q %.2f", value)
	case "ms":
		if abs(value) < 1 &&
		   value !=
			   0 {return fmt.tprintf("%+.2f ms", value) if info.minimum < 0 else fmt.tprintf("%.2f ms", value)}
		return(
			fmt.tprintf("%+.1f ms", value) if info.minimum < 0 else fmt.tprintf("%.1f ms", value) \
		)
	}
	return fmt.tprintf("%.1f dB", value)
}

// Display only the pending drag value. One guarded transaction on release
// publishes the change and makes it one undo step.
@(private)
mix_control :: proc(
	c: ^Canvas,
	e: ^Editor,
	b: Box,
	title: string,
	op: Mix_Op,
	index, field: int,
	a: ^Action,
) {
	act := Action {
		op    = .MixDrag,
		row   = index,
		col   = field,
		delta = int(op),
	}
	info, value, ok := mix_field(e, act)
	if !ok {return}
	d := &e.drag
	dragging := d.action == act
	selected := e.mix.field == field && op == .Parameter
	hot := over(c, b)
	if hot {a^ = act}
	if dragging {value = mix_units(info, f64(d.value) / MIX_RESOLUTION)}
	fill(c, b, c.theme.focus if hot || dragging else c.theme.strip)
	if selected {fill(c, {b.x, b.y, 2, b.h}, c.theme.accent)}
	value_ink := c.theme.accent if dragging || selected else c.theme.fg
	fitted_label(c, {b.x + 7, b.y, b.w - 86, b.h - 4}, title, c.theme.dim, .Body)
	if op == .Output_Level || op == .Send_Level {
		level_readout(c, {b.x + b.w - 80, b.y, 80, b.h - 5}, value, value_ink, .Body)
	} else {
		label(
			c,
			{b.x + b.w - 77, b.y, 76, b.h - 3},
			mix_value_text(info, value),
			value_ink,
			.Caption,
			true,
		)
	}
	x, w, y := b.x + 7, b.w - 14, b.y + b.h - 5
	fill(c, {x, y, w, 2}, c.theme.rule)
	n := clamp(int(f64(w) * mix_normal(info, value)), 0, w)
	fill(c, {x, y, n, 2}, c.theme.accent if selected || hot || dragging else c.theme.dim)
	if info.unit != "bool" {fill(c, {x + clamp(n - 1, 0, w - 3), y - 2, 3, 6}, value_ink)}
}

@(private)
convolver_waveform_view :: proc(c: ^Canvas, e: ^Editor, b: Box, fx: ^model.Effect, a: ^Action) {
	// Top row: IR preset pills (Studio / Plate / Hall) + Sample picker + Import WAV IR.
	bar_h :: 24
	p := e.current.project
	names := [3]string{"Studio", "Plate", "Hall"}
	assets := [3]string{":studio", ":plate", ":hall"}
	btn_w := max(44, (b.w - 16) / 5)
	for i in 0 ..< 3 {
		pb := Box{b.x + i * (btn_w + 4), b.y, btn_w, bar_h}
		active := fx.asset == assets[i]
		hot := over(c, pb)
		frame_box(
			c,
			pb,
			c.theme.armed if active else (c.theme.hover if hot else c.theme.strip),
			c.theme.accent if active || hot else c.theme.rule,
		)
		label(c, pb, names[i], c.theme.accent if active else c.theme.fg, .Small, true)
		if hot {a^ = mix_button(.Set_Asset, i)}
	}
	sample_x := b.x + 3 * (btn_w + 4)
	sample_b := Box{sample_x, b.y, btn_w, bar_h}
	has_samples := impulse_count(p) > 0
	is_custom := fx.asset != ":studio" && fx.asset != ":plate" && fx.asset != ":hall"
	shot := over(c, sample_b) && has_samples
	frame_box(
		c,
		sample_b,
		c.theme.armed if is_custom else (c.theme.hover if shot else c.theme.strip),
		c.theme.accent if is_custom || shot else c.theme.rule,
	)
	label(c, sample_b, "IR WAV", c.theme.fg if has_samples else c.theme.disabled, .Small, true)
	if shot {a^ = mix_button(.Page, int(Mixer_Page.Impulse))}

	imp_x := sample_x + btn_w + 4
	imp_b := Box{imp_x, b.y, max(40, b.x + b.w - imp_x), bar_h}
	ihot := over(c, imp_b)
	frame_box(
		c,
		imp_b,
		c.theme.hover if ihot else c.theme.strip,
		c.theme.accent if ihot else c.theme.rule,
	)
	label(c, imp_b, "Import", c.theme.accent if ihot else c.theme.fg, .Small, true)
	if ihot {a^ = mix_button(.Import_IR)}

	// Waveform preview box showing the exact shaped impulse response.
	wf := Box{b.x, b.y + bar_h + 4, b.w, max(36, b.h - bar_h - 8)}
	frame_box(c, wf, c.theme.bg, c.theme.rule)
	shape := audio.Convolver_Shape {
		ir_start    = model.effect_value(fx, "ir_start"),
		ir_end      = model.effect_value(fx, "ir_end"),
		fade_in_ms  = model.effect_value(fx, "fade_in_ms"),
		fade_out_ms = model.effect_value(fx, "fade_out_ms"),
		reverse     = model.effect_value(fx, "reverse") >= 0.5,
	}
	cache := &e.mix.ir_wave
	cur_id := mix_id(fx.asset)
	if !cache.valid || cache.asset != cur_id || cache.shape != shape {
		peaks, perr := audio.convolver_waveform_peaks(
			e.root,
			fx.asset,
			RATE,
			shape,
			len(cache.peaks),
			context.temp_allocator,
		)
		cache.asset = cur_id
		cache.shape = shape
		cache.peaks = {}
		if perr == "" && len(peaks) == len(cache.peaks) {
			copy(cache.peaks[:], peaks)
			cache.valid = true
		} else {
			cache.valid = false
		}
	}
	mid_y := wf.y + wf.h / 2
	fill(c, {wf.x + 1, mid_y, wf.w - 2, 1}, c.theme.line)
	if cache.valid && wf.w > 4 {
		inner_w := wf.w - 4
		max_h := max(2, (wf.h - 6) / 2)
		for px in 0 ..< inner_w {
			bin := px * len(cache.peaks) / inner_w
			amp := int(math.round(f64(cache.peaks[bin]) * f64(max_h)))
			if amp < 1 {amp = 1}
			fill(c, {wf.x + 2 + px, mid_y - amp, 1, amp * 2}, c.theme.accent)
		}
	}
	if shape.reverse {
		label(c, {wf.x + wf.w - 40, wf.y + 2, 36, 16}, "REV", c.theme.warn, .Small, true)
	}
}

@(private)
mix_effect_view :: proc(c: ^Canvas, e: ^Editor, b: Box, index: int, a: ^Action) {
	fx := &e.current.project.effects[index]
	area := b
	if fx.kind == "convolver" && b.h >= 120 {
		wf_h := clamp(b.h / 3, 76, 118)
		convolver_waveform_view(c, e, {b.x, b.y, b.w, wf_h}, fx, a)
		area = {b.x, b.y + wf_h + 4, b.w, b.h - wf_h - 4}
	} else if fx.kind == "custom_dsp" && b.h >= 90 {
		custom_dsp_mode_bar(c, {b.x, b.y, b.w, 24}, fx, a)
		area = {b.x, b.y + 28, b.w, b.h - 28}
	}
	specs := model.effect_parameters(fx.kind)
	e.mix.field = clamp(e.mix.field, 0, len(specs) - 1)
	columns := 2 if area.h < len(specs) * 32 else 1
	rows := (len(specs) + columns - 1) / columns
	h := min(46, area.h / max(1, rows))
	w := (area.w + 4) / columns
	for spec, i in specs {
		box := Box{area.x + (i % columns) * w, area.y + (i / columns) * h, w - 4, h - 3}
		mix_control(c, e, box, mix_field_name(spec.name), .Parameter, index, i, a)
	}
}

@(private)
mix_choices :: proc(c: ^Canvas, e: ^Editor, b: Box, ch: ^Mixer_Channel, a: ^Action) {
	p := e.current.project
	m := &e.mix
	right := b.x + b.w
	add := m.page == .Add
	output := m.page == .Output
	asset := m.page == .Impulse
	count := len(p.tracks) + (1 if output else 0)
	if asset {count = impulse_count(p)}
	if add {count = 6}
	h := min(35, max(24, b.h / max(1, min(6, count))))
	if output && m.count == 0 {m.offset = max(0, m.field - max(1, b.h / h) / 2)}
	r := mixer_rows(m, b, h, count)
	if r.v == nil {return}
	m.field = clamp(m.field, 0, max(0, count - 1))
	d := rows_begin(c, r)
	for i in d.first ..< d.end {
		row := Box{b.x, d.y + (i - d.first) * h, d.w, h - 1}
		if output {
			mix_output_row(c, e, row, ch, i - 1, a)
			continue
		}
		button, title, enabled, checked := mix_choice(e, ch, i)
		hot := over(c, row) && enabled
		fill(c, row, c.theme.focus if hot || m.keyboard && i == m.field else c.theme.strip)
		if m.keyboard && i == m.field {fill(c, {row.x, row.y, 2, row.h}, c.theme.accent)}
		label(
			c,
			{row.x + 10, row.y, row.w - 42, row.h},
			title,
			c.theme.fg if enabled else c.theme.disabled,
			.Body,
		)
		if enabled {
			icon(
				c,
				{b.x + d.w - 30, row.y, 26, row.h},
				.Check if checked else .Plus,
				c.theme.accent if checked || hot else c.theme.dim,
			)
		}
		if hot {a^ = button}
	}
	rows_end(c, r, d)
	mixer_list_pager(c, m, r, {right - 52, b.y - 34, 26, 30}, a)
}

// Draw after the rows so the final frame of a glide also updates
// the enabled state at either end.
@(private)
mixer_list_pager :: proc(c: ^Canvas, m: ^Mixer_State, r: List_Rows, b: Box, a: ^Action) {
	limit := rows_limit(r)
	if limit == 0 {return}
	if tool(c, b, .Left, false, m.list.offset > 0) {a^ = mix_button(.Pick, -m.rows)}
	next := Box{b.x + b.w, b.y, b.w, b.h}
	if tool(c, next, .Right, false, m.list.offset < f64(limit)) {a^ = mix_button(.Pick, m.rows)}
}

@(private)
mix_choice :: proc(e: ^Editor, ch: ^Mixer_Channel, i: int) -> (Action, string, bool, bool) {
	p := e.current.project
	m := &e.mix
	add := m.page == .Add
	asset := m.page == .Impulse
	output := m.page == .Output
	convolvers := 0
	limiter := false
	for stage in p.effects {
		if stage.kind == "convolver" {convolvers += 1}
		if stage.track == ch.id && stage.kind == "limiter" && !stage.bypassed {limiter = true}
	}
	add_titles := [6]string {
		"Compressor",
		"Convolver",
		"EQ",
		"Limiter",
		"Custom DSP",
		"VST3 / CLAP Plug-in…",
	}
	title: string
	button := mix_button(.Insert, i)
	enabled := true
	checked := false
	if add {
		title = add_titles[i]
		if i == 1 {enabled = convolvers < model.MAX_CONVOLVERS}
		if i == 3 {enabled = !limiter}
	} else if asset {
		// Visible ordinals skip virtual instruments. Actions always carry
		// the original project row, including for keyboard navigation.
		index := i
		for sample, row in p.samples {
			if sample.kind != "" {continue}
			if index == 0 {return mix_button(.Insert, row), sample.name, true, false}
			index -= 1
		}
		return {}, "", false, false
	} else {
		dst := i - (1 if output else 0)
		if dst >= len(p.tracks) {return {}, "", false, false}
		title = fmt.tprintf("%02d     %s", dst + 1, p.tracks[dst].name) if dst >= 0 else "Master"
		button = mix_button(.Set_Output if output else .Set_Send, dst)
		checked = output && ch.output == dst
		enabled = mix_route_status(e, ch, dst, Mix_Op(button.delta)) == .Ready
	}
	return button, title, enabled, checked
}

// Each destination has one role: main, parallel or disconnected. Keep the
// dB control in the same column for every active route.
@(private)
mix_output_row :: proc(c: ^Canvas, e: ^Editor, b: Box, ch: ^Mixer_Channel, dst: int, a: ^Action) {
	p, m := e.current.project, &e.mix
	feed := mix_send_index(p, ch, dst)
	current := dst == ch.output
	main := mix_route_status(e, ch, dst, .Set_Output)
	parallel := mix_route_status(e, ch, dst, .Parallel)
	enabled := main == .Ready || parallel == .Ready
	right := b.x + b.w
	selected := m.keyboard && m.field == dst + 1
	fill(c, b, c.theme.focus if selected else c.theme.strip)
	if selected {fill(c, {b.x, b.y, 2, b.h}, c.theme.accent)}
	title := fmt.tprintf("%02d   %s", dst + 1, p.tracks[dst].name) if dst >= 0 else "Master"
	name := Box{b.x + 5, b.y, b.w - 160, b.h}
	if current || feed >= 0 {
		icon(c, {name.x, name.y, 20, name.h}, .Check, c.theme.accent)
		name.x += 21
		name.w -= 21
	}
	fitted_label(c, name, title, c.theme.fg if enabled else c.theme.soft, .Caption)
	if !enabled {
		label(
			c,
			{right - 144, b.y, 140, b.h},
			mix_status_label(main),
			c.theme.soft,
			.Caption,
			true,
		)
		return
	}
	role := Box{right - 150, b.y + 2, 64, b.h - 4}
	level := Box{right - 82, b.y, 82, b.h}
	if current {
		fill(c, role, tint(c.theme.strip, c.theme.accent, 15))
		label(c, role, "Main", c.theme.accent, .Caption, true)
		mix_control(c, e, level, "", .Output_Level, ch.row, dst + 1, a)
	} else if feed >= 0 {
		hot := over(c, role)
		fill(c, role, tint(c.theme.strip, c.theme.warn if hot else c.theme.accent, 15))
		label(
			c,
			role,
			"Remove" if hot else "Feed",
			c.theme.warn if hot else c.theme.accent,
			.Caption,
			true,
		)
		if hot {a^ = mix_button(.Parallel, dst)}
		mix_control(c, e, level, "", .Send_Level, feed, dst + 1, a)
	} else {
		wants_main := main == .Ready && (over(c, role) || over(c, name))
		wants_feed := parallel == .Ready && over(c, level)
		frame_box(
			c,
			role,
			c.theme.focus if wants_main else c.theme.strip,
			c.theme.accent if wants_main else c.theme.rule,
		)
		label(c, role, "Main", c.theme.fg if main == .Ready else c.theme.disabled, .Caption, true)
		frame_box(
			c,
			{level.x, b.y + 2, level.w, b.h - 4},
			c.theme.focus if wants_feed else c.theme.strip,
			c.theme.accent if wants_feed else c.theme.rule,
		)
		label(
			c,
			level,
			"+ Feed",
			c.theme.accent if parallel == .Ready else c.theme.disabled,
			.Caption,
			true,
		)
		if wants_main {a^ = mix_button(.Set_Output, dst)}
		if wants_feed {a^ = mix_button(.Parallel, dst)}
	}
}
