package main

import "../../src/audio"
import "../../src/model"
import pref "../../src/preferences"
import "core:fmt"
import "core:math"

@(private = "file")
MIXER_MASTER_RESERVE :: 178
@(private = "file")
MIXER_MASTER_W :: 160
@(private = "file")
MIXER_COMPACT_STEP :: 56
@(private = "file")
MIXER_MIN_STEP :: 104
@(private = "file")
MIXER_MAX_STEP :: 148
@(private = "file")
MIXER_WIDE_MIN_STEP :: 130
@(private = "file")
MIXER_WIDE_MAX_STEP :: 176

Mixer_Layout :: struct {
	y, h:               int,
	rail_y, rail_h:     int,
	fader_top:          int,
	fader_len:          int,
	master_x, master_w: int,
	visible:            int,
	step:               int,
	slide, pixels:      int,
	strip_w:            int,
	first:              int,
	count:              int,
	empty_bay:          Box,
}

Mixer_Strip_Parts :: struct {
	strip:      Box,
	header:     Box,
	mute:       Box,
	solo:       Box,
	listen:     Box,
	pan_read:   Box,
	pan_bar:    Box,
	stereo_bar: Box,
	clip_l:     Box,
	clip_r:     Box,
	meter_well: Box,
	meter_l:    Box,
	meter_r:    Box,
	scale_x:    int,
	scale_w:    int,
	fader_x:    int,
	cap_w:      int,
	fader_hit:  Box,
	readout:    Box,
	output:     Box,
	latency:    Box,
}

// Leave fixed output and track-latency selectors below the gain readout on every strip,
// plus a 24px FL-style visual routing cable & send-knob rail along the bottom.
mixer_layout :: proc(
	c_w, split, bottom, track_count, first_track: int,
	density: pref.Mixer_Density = .Normal,
) -> Mixer_Layout {
	y := split + 48
	rail_h := 22
	h := max(180, bottom - y - rail_h - 2)
	rail_y := y + h + 1
	fader_top := y + 110
	fader_len := max(1, h - 186)
	min_step, max_step := MIXER_MIN_STEP, MIXER_MAX_STEP
	switch density {
	case .Compact:
		min_step, max_step = MIXER_COMPACT_STEP, MIXER_COMPACT_STEP + 6
	case .Normal:
		min_step, max_step = MIXER_MIN_STEP, MIXER_MAX_STEP
	case .Wide:
		min_step, max_step = MIXER_WIDE_MIN_STEP, MIXER_WIDE_MAX_STEP
	}
	area_w := max(min_step, c_w - SIDE - MIXER_MASTER_RESERVE)
	visible := max(1, area_w / min_step)
	shown_denom := min(visible, max(1, track_count))
	step := clamp(area_w / shown_denom, min_step, max_step)
	strip_w := max(48, step - 4)
	first := clamp(first_track, 0, max(0, track_count - visible))
	count := min(max(0, track_count - first), visible)
	master_x := c_w - MIXER_MASTER_W - 8
	strips_end := SIDE + 10 + step * count
	rem_w := master_x - 8 - strips_end
	empty_bay := Box{strips_end, y, rem_w, h} if rem_w >= 40 else Box{}
	return {
		y = y,
		h = h,
		rail_y = rail_y,
		rail_h = rail_h,
		fader_top = fader_top,
		fader_len = fader_len,
		master_x = master_x,
		master_w = MIXER_MASTER_W,
		visible = visible,
		step = step,
		strip_w = strip_w,
		first = first,
		count = count,
		empty_bay = empty_bay,
	}
}

mixer_strip_parts :: proc(ml: Mixer_Layout, col: int) -> Mixer_Strip_Parts {
	sx := SIDE + 10 + ml.step * col - ml.slide
	sw := ml.strip_w
	y := ml.y
	top := ml.fader_top
	length := ml.fader_len
	bot := top + length
	compact := sw < 92

	mw := 4 if compact else (7 if sw >= 150 else 6)
	meters_w := mw * 2 + 2
	scale_w := 0 if compact else 24
	cap_w := 20 if compact else (30 if sw >= 140 else 24)
	gap := 4 if compact else clamp((sw - meters_w - scale_w - cap_w - 16) / 3, 4, 12)
	inner_w := meters_w + gap + scale_w + (gap if scale_w > 0 else 0) + cap_w
	left_x := sx + max(3, (sw - inner_w) / 2)
	meter_x := left_x
	scale_x := meter_x + meters_w + gap
	fader_x := (scale_x + scale_w + gap if scale_w > 0 else meter_x + meters_w + gap) + cap_w / 2

	pan_x := sx + (5 if compact else 8)
	pan_w := max(1, sw - (10 if compact else 16))
	btn_y := y + 36
	btn_w := max(14, (sw - 8) / 3 - 1) if compact else 18
	mute := Box{sx + 4, btn_y, btn_w, 18}
	solo := Box{mute.x + btn_w + 1, btn_y, btn_w, 18}
	listen := Box{solo.x + btn_w + 1, btn_y, btn_w, 18}
	pan_read_w := 0 if compact else max(22, min(42, sw - (listen.x + listen.w - sx) - 6))
	pan_read := Box{sx + sw - 4 - pan_read_w, btn_y, pan_read_w, 18}

	return {
		strip = {sx, y, sw, ml.h},
		header = {sx + 1, y + 3, sw - 2, 28},
		mute = mute,
		solo = solo,
		listen = listen,
		pan_read = pan_read,
		pan_bar = {pan_x, y + 56, pan_w, 16},
		stereo_bar = {pan_x, y + 74, pan_w, 16},
		clip_l = {meter_x, top - 10, mw, 5},
		clip_r = {meter_x + mw + 2, top - 10, mw, 5},
		meter_well = {meter_x - 2, top - 1, meters_w + 4, length + 2},
		meter_l = {meter_x, top, mw, length},
		meter_r = {meter_x + mw + 2, top, mw, length},
		scale_x = scale_x,
		scale_w = scale_w,
		fader_x = fader_x,
		cap_w = cap_w,
		fader_hit = {sx, top - 12, sw, length + 24},
		readout = {sx + 4, bot + 13, sw - 8, 19},
		output = {sx + 4, y + ml.h - 42, sw - 8, 20},
		latency = {sx + 4, y + ml.h - 21, sw - 8, 19},
	}
}

mixer_fader_y :: proc(ml: Mixer_Layout, gain_tenths: int) -> int {
	return ml.fader_top + ml.fader_len * clamp(120 - gain_tenths, 0, 720) / 720
}

mixer_fader_gain :: proc(ml: Mixer_Layout, my: int) -> int {
	return clamp(120 - (my - ml.fader_top) * 720 / max(1, ml.fader_len), -600, 120)
}

mixer_pan_delta :: proc(pan_bar: Box, mx: int) -> int {
	return clamp((mx - pan_bar.x) * 200 / max(1, pan_bar.w) - 100, -100, 100)
}

@(private)
frame_box :: proc(c: ^Canvas, b: Box, bg, border: u32) {
	fill(c, b, bg)
	fill(c, {b.x, b.y, b.w, 1}, border)
	fill(c, {b.x, b.y + b.h - 1, b.w, 1}, border)
	fill(c, {b.x, b.y, 1, b.h}, border)
	fill(c, {b.x + b.w - 1, b.y, 1, b.h}, border)
}

@(private)
mixer_switch :: proc(c: ^Canvas, b: Box, text: string, active: bool, active_col: u32) -> bool {
	hot := over(c, b)
	bg: u32 = active_col if active else (c.theme.hover if hot else c.theme.focus)
	border: u32 = active_col if active else (c.theme.keyline if hot else c.theme.rule)
	fg: u32 = c.theme.ink if active else (c.theme.fg if hot else c.theme.dim)
	frame_box(c, b, bg, border)
	label(c, b, text, fg, .Small, true)
	return hot
}

@(private)
mixer_geometry :: proc(c: ^Canvas, e: ^Editor, l: Layout) -> (Mixer_Layout, Box, bool) {
	width := c.w - SIDE
	wide := width >= 830
	reserve := clamp(width / 3, 332, 384) if wide else 0
	p := e.current.project
	vis_tracks: [model.MAX_ITEMS]int
	vis_count := visible_mixer_tracks(p, &vis_tracks)
	ml := mixer_layout(
		c.w - reserve,
		l.split,
		l.bottom,
		vis_count,
		e.mix.first,
		e.settings.current.mixer_density,
	)
	panel_w := reserve if wide else min(360, width)
	return ml, Box{c.w - panel_w, ml.y, panel_w - 6, ml.h}, wide
}

@(private)
mixer_bar :: proc(c: ^Canvas, e: ^Editor, ml: Mixer_Layout, a: ^Action) -> bool {
	right := c.w - 60
	if right - SIDE - c.tab_end < 146 {return false}
	p := e.current.project
	vis_tracks: [model.MAX_ITEMS]int
	count := visible_mixer_tracks(p, &vis_tracks)
	// Collapsible orchestral folder group pills (e.g. Strings, Brass, Woodwinds).
	gx := SIDE + c.tab_end + 8
	g_limit := right - 232
	for g, gi in p.track_groups {
		gw := clamp(len(g.name) * 7 + 26, 56, 118)
		if gx + gw > g_limit {break}
		gb := Box{gx, 3, gw, 26}
		hot := over(c, gb)
		frame_box(
			c,
			gb,
			c.theme.armed if g.collapsed else (c.theme.hover if hot else c.theme.strip),
			c.theme.accent if g.collapsed || hot else c.theme.rule,
		)
		prefix := "▸ " if g.collapsed else "▾ "
		fitted_label(
			c,
			{gb.x + 6, gb.y, gb.w - 10, gb.h},
			fmt.tprintf("%s%s", prefix, g.name),
			c.theme.accent if g.collapsed else c.theme.fg,
			.Small,
		)
		if hot {a^ = mix_button(.Toggle_Group, gi)}
		gx += gw + 4
	}
	// Density switcher pill (Compact / Normal / Wide) for orchestral multi-channel visibility.
	if right - SIDE - c.tab_end >= 230 {
		dens := e.settings.current.mixer_density
		dlabel := "Compact" if dens == .Compact else ("Wide" if dens == .Wide else "Normal")
		db := Box{right - 224, 3, 76, 26}
		hot := over(c, db)
		frame_box(
			c,
			db,
			c.theme.hover if hot else c.theme.strip,
			c.theme.accent if hot else c.theme.rule,
		)
		label(
			c,
			db,
			dlabel,
			c.theme.accent if dens == .Compact || hot else c.theme.dim,
			.Small,
			true,
		)
		if hot {a^ = mix_button(.Density)}
	}
	if count > ml.visible {
		mixer_pager(c, e, ml, {right - 140, 3, 140, 26}, a)
	} else {
		label(
			c,
			{right - 82, 3, 82, 26},
			fmt.tprintf("%d channels", count),
			c.theme.soft,
			.Small,
			true,
		)
	}
	return true
}

@(private)
mixer_pager :: proc(c: ^Canvas, e: ^Editor, ml: Mixer_Layout, b: Box, a: ^Action) {
	total := len(e.current.project.tracks)
	if tool(
		c,
		{b.x, b.y, 24, b.h},
		.Left,
		false,
		ml.first > 0 || ml.slide > 0 || ml.pixels > 0,
	) {a^ = mix_button(.Bank, -ml.visible)}
	if tool(
		c,
		{b.x + b.w - 24, b.y, 24, b.h},
		.Right,
		false,
		e.mix.bank.painted < f64(e.mix.bank.limit),
	) {a^ = mix_button(.Bank, ml.visible)}
	label(
		c,
		{b.x + 24, b.y, b.w - 48, b.h},
		fmt.tprintf("%d–%d / %d", ml.first + 1, ml.first + ml.count, total),
		c.theme.dim,
		.Small,
		true,
	)
}

@(private)
mixer_inspect :: proc(c: ^Canvas, e: ^Editor, row: int, b: Box, selected: bool, a: ^Action) {
	p := e.current.project
	id := p.tracks[row].id if row >= 0 else ""
	active := false
	for fx in p.effects {
		if fx.track == id && !fx.bypassed {active = true; break}
	}
	if !active {
		for sl in p.plugin_slots {
			if sl.track == id && !sl.bypassed {active = true; break}
		}
	}
	hot := over(c, b)
	fill(c, b, c.theme.armed if selected else (c.theme.hover if hot else c.theme.focus))
	label(c, b, "FX", c.theme.accent if active || selected else c.theme.dim, .Small, true)
	if row >= 0 && len(p.prints) > 0 {
		if i := model.print_index(p, id); i >= 0 {
			_, ink, _ := source_state(c, e, row, i)
			fill(c, {b.x + 2, b.y + b.h - 2, b.w - 4, 2}, ink)
		}
	}
	if hot {a^ = mix_button(.Inspect, row)}
}

@(private = "file")
mixer_empty_bay :: proc(c: ^Canvas, ml: Mixer_Layout, a: ^Action) {
	bay := ml.empty_bay
	if bay.w < 40 {return}
	frame_box(c, bay, c.theme.bg, c.theme.line)
	// Faint horizontal console rails align unpopulated blanking plates with strips and Master.
	fill(c, {bay.x + 1, bay.y + 34, bay.w - 2, 1}, c.theme.strip)
	fill(c, {bay.x + 1, bay.y + 98, bay.w - 2, 1}, c.theme.strip)
	slot_w := clamp(ml.step, 130, 180)
	for x := bay.x + slot_w; x < bay.x + bay.w - 24; x += slot_w {
		fill(c, {x, bay.y + 1, 1, bay.h - 2}, c.theme.strip)
	}
	if bay.w >= 112 {
		add_w := min(124, bay.w - 24)
		b := Box{bay.x + 12, bay.y + 40, add_w, 26}
		hot := over(c, b)
		frame_box(
			c,
			b,
			c.theme.hover if hot else c.theme.strip,
			c.theme.keyline if hot else c.theme.rule,
		)
		icon(c, {b.x + 4, b.y, 22, b.h}, .Plus, c.theme.fg if hot else c.theme.dim)
		label(
			c,
			{b.x + 26, b.y, b.w - 30, b.h},
			"New track",
			c.theme.fg if hot else c.theme.dim,
			.Caption,
		)
		if hot {
			a^ = {
				op    = .Variation,
				delta = int(Variation.New),
			}
		}
	}
}

@(private = "file")
mixer_master :: proc(
	c: ^Canvas,
	e: ^Editor,
	ml: Mixer_Layout,
	a: ^Action,
	selected, paging: bool,
) {
	mx := ml.master_x
	mw := ml.master_w
	y := ml.y
	h := ml.h
	top := ml.fader_top
	length := ml.fader_len
	bot := top + length

	frame_box(c, {mx, y, mw, h}, c.theme.panel, c.theme.rule)
	fill(c, {mx, y, 1, h}, c.theme.keyline)
	fill(c, {mx, y, mw, 2}, c.theme.accent)
	master := Box{mx + 4, y + 4, 66, 28}
	if over(c, master) {fill(c, master, c.theme.focus); a^ = measure_button(.Inspect)}
	label(
		c,
		{mx + 9, y + 4, 65, 28},
		"MASTER",
		c.theme.accent if selected && e.mix.page == .Loudness else c.theme.fg,
		.Bold,
	)
	monitoring := e.listen.bus.n != 0 || len(e.listen.lanes) > 0
	if mixer_switch(
		c,
		{mx + 75, y + 6, 44, 22},
		"Clear",
		monitoring,
		c.theme.warn,
	) {a^ = listen_button(.Clear)}
	mixer_inspect(c, e, -1, {mx + mw - 42, y + 6, 32, 22}, selected && e.mix.page != .Loudness, a)
	fill(c, {mx + 1, y + 34, mw - 2, 1}, c.theme.line)

	peak_l := e.meters.x
	peak_r := e.meters.y
	peak := max(peak_l, peak_r)
	clipped := peak >= 1.0

	// Digital peak readout box (aligned with channel M/S row).
	peak_box := Box{mx + 12, y + 40, mw - 24, 22}
	if over(c, peak_box) {a^ = measure_button(.Inspect)}
	frame_box(
		c,
		peak_box,
		c.theme.focus if over(c, peak_box) else c.theme.bg,
		c.theme.warn if clipped else c.theme.rule,
	)
	level_readout(
		c,
		peak_box,
		master_db(e),
		c.theme.warn if e.level_ui.value >= 1 else c.theme.fg,
		.Bold,
	)

	// Dedicated per-channel master clip lamps (unlit silkscreen until >= 0 dBFS).
	half_w := (mw - 28) / 2
	clip_l_box := Box{mx + 12, y + 70, half_w, 20}
	clip_r_box := Box{mx + 16 + half_w, y + 70, mw - 28 - half_w, 20}
	clip_l := peak_l >= 1.0
	clip_r := peak_r >= 1.0
	unlit_fg: u32 = c.theme.disabled
	frame_box(
		c,
		clip_l_box,
		c.theme.warn if clip_l else c.theme.bg,
		c.theme.warn if clip_l else c.theme.rule,
	)
	label(c, clip_l_box, "L CLIP", c.theme.ink if clip_l else unlit_fg, .Small, true)
	frame_box(
		c,
		clip_r_box,
		c.theme.warn if clip_r else c.theme.bg,
		c.theme.warn if clip_r else c.theme.rule,
	)
	label(c, clip_r_box, "R CLIP", c.theme.ink if clip_r else unlit_fg, .Small, true)
	fill(c, {mx + 1, y + 93, mw - 2, 1}, c.theme.line)

	// Stereo L/R meters aligned strictly with channel fader_top..fader_bot.
	bar_w := 18
	bar_gap := 6
	meters_w := bar_w * 2 + bar_gap
	meters_x := mx + 74
	frame_box(c, {meters_x - 3, top - 1, meters_w + 6, length + 2}, c.theme.bg, c.theme.rule)

	// Per-channel L/R clip LED jewels directly above meter bars (aligned with channels).
	frame_box(
		c,
		{meters_x - 1, top - 11, bar_w + 2, 7},
		c.theme.warn if clip_l else c.theme.bg,
		c.theme.warn if clip_l else c.theme.rule,
	)
	frame_box(
		c,
		{meters_x + bar_w + bar_gap - 1, top - 11, bar_w + 2, 7},
		c.theme.warn if clip_r else c.theme.bg,
		c.theme.warn if clip_r else c.theme.rule,
	)

	vertical_level(c, {meters_x, top, bar_w, length}, peak_l, 0)
	vertical_level(c, {meters_x + bar_w + bar_gap, top, bar_w, length}, peak_r, 0)

	// Hardware dB scale with collision-free spacing at every height (1060x680..1708x1064).
	last_label_y := -1000
	for db in ([9]int{0, -3, -6, -12, -18, -24, -36, -48, -60}) {
		yy := top + (-db) * length / 60
		tick_col: u32 = c.theme.keyline if db == 0 || db == -12 else c.theme.rule
		fill(c, {meters_x - 9, yy, 6, 1}, tick_col)
		fill(c, {meters_x + meters_w + 3, yy, 6, 1}, tick_col)
		if yy - last_label_y >= 15 || db == -60 {
			col: u32 = c.theme.dim if db == 0 else c.theme.soft
			label(c, {mx + 14, yy - 7, 46, 14}, fmt.tprint(db), col, .Small, true)
			last_label_y = yy
		}
	}

	label(c, {meters_x, bot + 3, bar_w, 12}, "L", c.theme.soft, .Small, true)
	label(c, {meters_x + bar_w + bar_gap, bot + 3, bar_w, 12}, "R", c.theme.soft, .Small, true)

	foot := Box{mx + 12, bot + 13, mw - 24, 19}
	if paging {mixer_pager(c, e, ml, foot, a); return}
	pdc_ms := 0.0
	if plan := e.current.plan; plan != nil && plan.latency > 0 && plan.rate > 0 {
		pdc_ms = f64(plan.latency) * 1000.0 / f64(plan.rate)
	}
	frame_box(
		c,
		foot,
		c.theme.warn if clipped else c.theme.bg,
		c.theme.warn if clipped else (c.theme.caution if pdc_ms >= 0.05 else c.theme.rule),
	)
	foot_txt :=
		"CLIPPING" if clipped else (fmt.tprintf("PDC %.1f ms", pdc_ms) if pdc_ms >= 0.05 else "STEREO")
	foot_ink: u32 =
		c.theme.ink if clipped else (c.theme.caution if pdc_ms >= 0.05 else c.theme.dim)
	label(c, foot, foot_txt, foot_ink, .Small, true)
}

mixer :: proc(c: ^Canvas, e: ^Editor, l: Layout, a: ^Action) {
	p := e.current.project
	ml, panel, wide := mixer_geometry(c, e, l)
	e.mix.wide = wide
	e.mix.list_area = {}
	// Keep hit testing independent of the last mouse motion. Wheel
	// packets can arrive before the next draw updates hover state.
	defer if c.local {
		r := e.space.geometry.panel_rects[.Mixer]
		for area in ([2]^Box{&e.mix.list_area, &e.mix.bank_area}) {
			if area.w <= 0 {continue}
			area.x += r.x - c.ox
			area.y += r.y - c.oy
			area.h = min(area.h, r.y + r.h - area.y)
		}
	}
	bank := mixer_bank(c, e, &ml, panel, !wide && e.mix.open)
	paging := !mixer_bar(c, e, ml, a) && len(p.tracks) > ml.visible
	channel := mix_channel(e)
	inspect := wide || e.mix.open


	any_solo := false
	for t in p.tracks {
		if t.solo {any_solo = true; break}
	}

	vis_tracks: [model.MAX_ITEMS]int
	vis_count := visible_mixer_tracks(p, &vis_tracks)
	clipped := ml.slide != 0 || ml.pixels != 0 || bank.w < ml.count * ml.step
	clip := list_clip(c, bank, clipped, ml.first * ml.step + ml.slide, ml.pixels, true)
	for col in 0 ..< ml.count {
		vis_idx := ml.first + col
		if vis_idx < 0 || vis_idx >= vis_count {continue}
		i := vis_tracks[vis_idx]
		t := p.tracks[i]
		parts := mixer_strip_parts(ml, col)
		sbox := parts.strip
		selected := channel.row == i
		audible := !t.muted && (!any_solo || t.solo)
		if plan := e.current.plan; plan != nil {
			audible = plan.source_audible[i] || audio.routed_bus_active(plan, i)
		}
		base_col := project_track_color(c, p, i)
		col_ink := base_col if audible else tint(c.theme.strip, base_col, 32)

		frame_box(
			c,
			sbox,
			c.theme.panel if selected else c.theme.strip,
			c.theme.keyline if selected else c.theme.rule,
		)
		fill(c, {sbox.x, sbox.y, sbox.w, 2}, col_ink)

		compact_strip := sbox.w < 80
		// Channel header: click to focus track, quiet index + track name.
		header := parts.header
		fx_w := 22 if compact_strip else 30
		header.w -= fx_w + 6
		if over(c, header) {
			fill(c, header, c.theme.focus)
			a^ = {
				op  = .Track,
				row = i,
			}
		}
		if compact_strip {
			fitted_label(
				c,
				{sbox.x + 3, sbox.y + 5, sbox.w - fx_w - 7, 26},
				fmt.tprintf("%d %s", i + 1, t.name),
				c.theme.fg if audible else c.theme.soft,
				.Small,
			)
		} else {
			label(
				c,
				{sbox.x + 7, sbox.y + 5, 19, 26},
				fmt.tprintf("%02d", i + 1),
				c.theme.accent if selected else c.theme.soft,
				.Small,
			)
			fitted_label(
				c,
				{sbox.x + 26, sbox.y + 5, sbox.w - 68, 26},
				t.name,
				c.theme.fg if audible else c.theme.soft,
				.Bold,
			)
		}
		mixer_inspect(
			c,
			e,
			i,
			{sbox.x + sbox.w - fx_w - 4, sbox.y + 6, fx_w, 22},
			inspect && i == channel.row,
			a,
		)
		fill(c, {sbox.x + 1, sbox.y + 34, sbox.w - 2, 1}, c.theme.line)

		// Mute / Solo switches + Pan value readout (always visible at all widths).
		if mixer_switch(c, parts.mute, "M", t.muted, c.theme.warn) {
			a^ = {
				op  = .Mute,
				row = i,
			}
		}
		if mixer_switch(c, parts.solo, "S", t.solo, c.theme.accent) {
			a^ = {
				op  = .Solo,
				row = i,
			}
		}

		if mixer_switch(c, parts.listen, "L", listen_id(&e.listen.bus) == t.id, c.theme.warn) {
			a^ = listen_button(.Bus, i)
		}
		pan, pan_on, dragging_pan := strip_reading(e, i, true)
		gain, gain_on, dragging_fader := strip_reading(e, i, false)
		stereo_act := Action {
			op    = .MixDrag,
			row   = i,
			delta = int(Mix_Op.Stereo_Width),
		}
		dragging_stereo := e.drag.action == stereo_act
		stereo_val :=
			mix_units(STEREO_INFO, f64(e.drag.value) / MIX_RESOLUTION) if dragging_stereo else track_stereo_width(p, t.id)
		stereo_hot := over(c, parts.stereo_bar) || dragging_stereo
		pan_col: u32 =
			c.theme.accent if dragging_pan || pan_on else (c.theme.soft if pan == 0 else c.theme.dim)
		if parts.pan_read.w > 0 {
			if stereo_hot ||
			   abs(stereo_val - 1.0) > 0.005 && !dragging_pan && !over(c, parts.pan_bar) {
				scol: u32 =
					c.theme.accent if dragging_stereo || abs(stereo_val - 1.0) > 0.005 else c.theme.dim
				stxt :=
					"Mono" if stereo_val <= 0.005 else ("0%" if abs(stereo_val - 1.0) < 0.005 else fmt.tprintf("%+.0f%%", (stereo_val - 1.0) * 100.0))
				frame_box(
					c,
					parts.pan_read,
					c.theme.bg,
					c.theme.accent if dragging_stereo else c.theme.rule,
				)
				label(c, parts.pan_read, stxt, scol, .Small, true)
			} else {
				automation_readout(c, a, parts.pan_read, i, true, pan_on, dragging_pan)
				// Pin the L/R suffix and the units column during a sweep.
				value_box := parts.pan_read
				value_box.w -= (value_box.w - 31) / 2
				if pan ==
				   0 {label(c, parts.pan_read, "C", pan_col, .Small, true)} else {figures(c, value_box, pan_text(pan), pan_col)}
			}
		}

		// Precision bipolar pan slider with center detent.
		pb := parts.pan_bar
		pan_hot := over(c, pb) || dragging_pan
		cx := pb.x + pb.w / 2
		tx := pb.x + pb.w * (100 + pan) / 200
		fill(c, {pb.x, pb.y + 6, pb.w, 4}, c.theme.bg)
		fill(c, {pb.x, pb.y + 5, pb.w, 1}, c.theme.rule)
		fill(c, {pb.x, pb.y + 10, pb.w, 1}, c.theme.rule)
		// End ticks and center detent.
		fill(c, {pb.x, pb.y + 3, 1, 10}, c.theme.rule)
		fill(c, {pb.x + pb.w - 1, pb.y + 3, 1, 10}, c.theme.rule)
		fill(c, {cx, pb.y + 2, 1, 12}, c.theme.keyline if pan == 0 else c.theme.soft)
		if pan != 0 {
			fill_x := min(cx, tx)
			fill_w := max(1, abs(tx - cx))
			fill(c, {fill_x, pb.y + 6, fill_w, 4}, c.theme.accent if dragging_pan else col_ink)
		}
		if pan_on {
			x := pb.x + int(math.round(f64(pb.w) * (1 + t.pan) / 2))
			fill(c, {x - 1, pb.y, 3, 3}, c.theme.accent)
		}
		thumb := Box{clamp(tx - 3, pb.x, pb.x + pb.w - 6), pb.y + 2, 6, 12}
		frame_box(
			c,
			thumb,
			c.theme.accent if dragging_pan else (c.theme.fg if pan_hot else c.theme.dim),
			c.theme.line,
		)
		if over(c, pb) {
			a^ = {
				op    = .Pan,
				row   = i,
				delta = mixer_pan_delta(pb, c.mx),
			}
		}

		// Bipolar Stereo Separation slider (-100% Mono .. 0% .. +100% Wide).
		sb := parts.stereo_bar
		scx := sb.x + sb.w / 2
		stx := sb.x + int(math.round(f64(sb.w) * clamp(stereo_val / 2.0, 0, 1)))
		fill(c, {sb.x, sb.y + 6, sb.w, 4}, c.theme.bg)
		fill(c, {sb.x, sb.y + 5, sb.w, 1}, c.theme.rule)
		fill(c, {sb.x, sb.y + 10, sb.w, 1}, c.theme.rule)
		fill(c, {sb.x, sb.y + 3, 1, 10}, c.theme.rule)
		fill(c, {sb.x + sb.w - 1, sb.y + 3, 1, 10}, c.theme.rule)
		fill(
			c,
			{scx, sb.y + 2, 1, 12},
			c.theme.keyline if abs(stereo_val - 1.0) < 0.005 else c.theme.soft,
		)
		if abs(stereo_val - 1.0) >= 0.005 {
			sfill_x := min(scx, stx)
			sfill_w := max(1, abs(stx - scx))
			sfill_col: u32 =
				c.theme.accent if dragging_stereo else (c.theme.caution if stereo_val < 1.0 else c.theme.positive)
			fill(c, {sfill_x, sb.y + 6, sfill_w, 4}, sfill_col)
		}
		sthumb := Box{clamp(stx - 3, sb.x, sb.x + sb.w - 6), sb.y + 2, 6, 12}
		frame_box(
			c,
			sthumb,
			c.theme.accent if dragging_stereo else (c.theme.fg if stereo_hot else c.theme.soft),
			c.theme.line,
		)
		if over(c, sb) {a^ = stereo_act}

		fill(c, {sbox.x + 1, sbox.y + 92, sbox.w - 2, 1}, c.theme.line)

		// Live stereo L/R meters with framed clip LEDs and shared hardware dB scale.
		ch_l := e.channels[i].x
		ch_r := e.channels[i].y
		frame_box(
			c,
			{parts.clip_l.x - 1, parts.clip_l.y - 1, parts.clip_l.w + 2, parts.clip_l.h + 2},
			c.theme.warn if ch_l >= 1.0 else c.theme.bg,
			c.theme.warn if ch_l >= 1.0 else c.theme.rule,
		)
		frame_box(
			c,
			{parts.clip_r.x - 1, parts.clip_r.y - 1, parts.clip_r.w + 2, parts.clip_r.h + 2},
			c.theme.warn if ch_r >= 1.0 else c.theme.bg,
			c.theme.warn if ch_r >= 1.0 else c.theme.rule,
		)
		frame_box(c, parts.meter_well, c.theme.bg, c.theme.rule)
		vertical_level(c, parts.meter_l, ch_l, 12)
		vertical_level(c, parts.meter_r, ch_r, 12)

		top := ml.fader_top
		length := ml.fader_len
		bot := top + length
		fx := parts.fader_x
		cap_half := parts.cap_w / 2

		// Hardware dB scale shared between stereo meters and fader.
		last_label_y := -1000
		for db in ([8]int{12, 6, 0, -6, -12, -24, -36, -60}) {
			yy := top + length * (12 - db) / 72
			is_unity := db == 0
			tick_col: u32 = c.theme.keyline if is_unity else c.theme.rule
			tick_len := 7 if is_unity else 4
			fill(
				c,
				{parts.meter_well.x + parts.meter_well.w, yy, 4 if is_unity else 2, 1},
				tick_col,
			)
			fill(c, {fx - cap_half - tick_len + 2, yy, tick_len, 1}, tick_col)
			fill(c, {fx + cap_half - 2, yy, tick_len, 1}, tick_col)
			if yy - last_label_y >= 15 || db == -60 {
				txt := "+12" if db == 12 else ("+6" if db == 6 else fmt.tprint(db))
				label(
					c,
					{parts.scale_x, yy - 7, parts.scale_w, 14},
					txt,
					c.theme.dim if is_unity else c.theme.soft,
					.Small,
					true,
				)
				last_label_y = yy
			}
		}

		// Recessed fader slot + subtle gain fill + machined square hardware cap.
		frame_box(c, {fx - 3, top - 1, 6, length + 2}, c.theme.bg, c.theme.rule)
		yy := mixer_fader_y(ml, gain)
		if bot > yy {
			fill(c, {fx - 1, yy, 2, bot - yy}, c.theme.accent if dragging_fader else col_ink)
		}
		if gain_on {
			y := mixer_fader_y(ml, int(math.round(t.gain_db * 10)))
			fill(c, {fx + parts.cap_w / 2 + 1, y - 1, 5, 3}, c.theme.accent)
		}
		fader_hot := over(c, parts.fader_hit) || dragging_fader
		cap_box := Box{fx - cap_half, yy - 9, parts.cap_w, 18}
		cap_border: u32 =
			c.theme.accent if dragging_fader else (c.theme.fg if fader_hot else c.theme.keyline)
		frame_box(c, cap_box, c.theme.focus, cap_border)
		fill(c, {cap_box.x + 1, cap_box.y + 1, cap_box.w - 2, 7}, c.theme.rule)
		fill(
			c,
			{cap_box.x + 1, yy - 1, cap_box.w - 2, 2},
			c.theme.accent if dragging_fader else (c.theme.fg if audible else c.theme.dim),
		)

		if over(c, parts.fader_hit) {
			a^ = {
				op    = .Fader,
				row   = i,
				delta = mixer_fader_gain(ml, c.my),
			}
		}

		if compact_strip {
			label(
				c,
				{parts.meter_well.x, bot + 2, parts.meter_well.w, 12},
				"LR",
				c.theme.soft,
				.Small,
				true,
			)
		} else {
			label(
				c,
				{parts.meter_l.x - 1, bot + 2, parts.meter_l.w + 1, 12},
				"L",
				c.theme.soft,
				.Small,
				true,
			)
			label(
				c,
				{parts.meter_r.x, bot + 2, parts.meter_r.w + 1, 12},
				"R",
				c.theme.soft,
				.Small,
				true,
			)
		}

		mixer_output_strip(c, e, parts.output, i, channel.row == i && e.mix.page == .Output, a)
		mixer_latency_strip(c, e, parts.latency, i, a)

		// Recessed digital dB readout (compact strips use crisp short readout so nothing clips).
		automation_readout(c, a, parts.readout, i, false, gain_on, dragging_fader)
		readout_ink: u32 =
			c.theme.accent if dragging_fader || gain_on else (c.theme.fg if audible else c.theme.soft)
		if compact_strip {
			db := f64(gain) / 10.0
			txt :=
				fmt.tprintf("+%.0f", db) if db >= 0.05 else (fmt.tprintf("%.0f", db) if db <= -9.95 else fmt.tprintf("%.1f", db))
			label(c, parts.readout, txt, readout_ink, .Small, true)
		} else {
			level_readout(c, parts.readout, f64(gain) / 10, readout_ink)
		}
	}

	restore_rows(c, clip)
	mixer_empty_bay(c, ml, a)
	mixer_master(c, e, ml, a, inspect && channel.row < 0, paging)
	mixer_routing_rail(c, e, ml, &channel, vis_tracks[:vis_count], a)
	if inspect {
		if over(c, panel) {a^ = {}}
		mix_inspector(c, e, panel, &channel, a)
	}
}

vertical_level :: proc(c: ^Canvas, b: Box, peak: f32, headroom := 0) {
	if b.w <= 0 || b.h <= 0 {return}
	fill(c, b, c.theme.bg)
	scale := 60 + headroom
	db := 20 * math.log10(max(0.0001, peak))
	lit_h := clamp(int(f32(b.h) * (db + 60) / f32(scale)), 0, b.h)
	// Fine 3px-pitch hardware LED segments (2px bar + 1px gap), with unlit wells.
	for i := 0; i + 2 <= b.h; i += 3 {
		seg_y := b.y + b.h - i - 2
		if i < lit_h {
			seg_db := f32(i) * f32(scale) / f32(b.h) - 60
			col: u32 = c.theme.positive
			if seg_db >= -12 {col = c.theme.caution}
			if seg_db >= -3 {col = c.theme.warn}
			fill(c, {b.x, seg_y, b.w, 2}, col)
		} else {
			fill(c, {b.x, seg_y, b.w, 2}, c.theme.panel)
		}
	}
}

// Keep hit testing and dragging tied to exactly the same bank geometry.
mixer_drag :: proc(e: ^Editor, c: ^Canvas, l: Layout, d: ^Drag) {
	ml, _, _ := mixer_geometry(c, e, l)
	if d.action.op == .Pan {
		pos, _ := scroll_pixels(e.mix.bank.painted, c.scale)
		ml.first, ml.slide = pos / ml.step, pos % ml.step
		d.value = mixer_pan_delta(mixer_strip_parts(ml, d.row - ml.first).pan_bar, c.mx)
	} else {
		d.value = mixer_fader_gain(ml, c.my)
	}
	monitor_mix(e, d)
}

// A compact route readout remains live even when the inspector is hidden.
@(private)
mixer_output_strip :: proc(c: ^Canvas, e: ^Editor, b: Box, row: int, active: bool, a: ^Action) {
	p := e.current.project
	id := p.tracks[row].id
	target, extra := -1, 0
	for r in p.routes {
		if r.source != id {continue}
		if r.send {extra += 1} else {target = model.index(p.tracks, r.destination)}
	}
	hot := over(c, b)
	if hot {a^ = mix_button(.Output_Picker, row)}
	ink := track_color(c, target) if target >= 0 else c.theme.dim
	if active || hot {ink = c.theme.accent}
	frame_box(
		c,
		b,
		c.theme.focus if hot || active else c.theme.strip,
		ink if active else c.theme.rule,
	)
	if b.w < 72 {
		short := "Mst" if target < 0 else fmt.tprintf("%02d", target + 1)
		if extra > 0 {short = fmt.tprintf("%s+%d", short, extra)}
		label(c, b, short, c.theme.accent if extra > 0 || active else c.theme.fg, .Small, true)
		return
	}
	icon(c, {b.x + 1, b.y, 21, b.h}, .Route, ink)
	name := p.tracks[target].name if target >= 0 else "Master"
	right := b.x + b.w - 20
	if extra > 0 {
		badge_w := 22 if extra < 10 else 32
		right -= badge_w
		fill(c, {right, b.y + 3, badge_w, b.h - 6}, tint(c.theme.strip, c.theme.accent, 18))
		label(
			c,
			{right, b.y, badge_w, b.h},
			fmt.tprintf("+%d", extra),
			c.theme.accent,
			.Small,
			true,
		)
	}
	fitted_label(c, {b.x + 24, b.y, right - b.x - 26, b.h}, name, c.theme.fg, .Caption)
	icon(c, {b.x + b.w - 20, b.y, 20, b.h}, .Down, ink)
}

// Per-track latency / auto-PDC indicator right at the bottom of each mixer strip.
// Amber = this track adds plugin/lookahead/manual latency; Teal = auto-compensated by PDC.
@(private)
mixer_latency_strip :: proc(c: ^Canvas, e: ^Editor, b: Box, row: int, a: ^Action) {
	act := Action {
		op    = .MixDrag,
		row   = row,
		delta = int(Mix_Op.Track_Delay),
	}
	dragging := e.drag.action == act
	hot := over(c, b) || dragging
	if over(c, b) {a^ = act}
	p := e.current.project
	manual_ms :=
		mix_units(DELAY_INFO, f64(e.drag.value) / MIX_RESOLUTION) if dragging else model.track_delay_ms(p, p.tracks[row].id)
	own_pdc_ms, total_pdc_ms := 0.0, 0.0
	if plan := e.current.plan; plan != nil && plan.rate > 0 {
		total_pdc_ms = f64(plan.latency) * 1000.0 / f64(plan.rate)
		if plan.inserts != nil &&
		   row >= 0 &&
		   row < len(plan.inserts.tracks) &&
		   plan.inserts.tracks[row] != nil {
			own_pdc_ms = f64(plan.inserts.tracks[row].latency) * 1000.0 / f64(plan.rate)
		}
	}
	has_manual := abs(manual_ms) >= 0.05
	has_own_pdc := own_pdc_ms >= 0.05
	has_comp_pdc := !has_own_pdc && total_pdc_ms >= 0.05
	ink: u32 = c.theme.soft
	border: u32 = c.theme.rule
	if dragging || has_manual {
		ink, border = c.theme.accent, c.theme.accent
	} else if has_own_pdc {
		// Amber clock when this track's compressor/limiter/convolver adds latency.
		ink, border = c.theme.caution, c.theme.caution
	} else if has_comp_pdc {
		// Teal clock when Sig automatically delays this track to compensate another track's latency.
		ink, border = c.theme.positive, c.theme.positive
	} else if hot {
		ink = c.theme.fg
	}
	frame_box(c, b, c.theme.focus if hot else c.theme.bg, border)
	if b.w >= 76 {
		txt := "0.0 ms"
		if dragging || has_manual {
			txt = fmt.tprintf("%+.1f ms", manual_ms)
		} else if has_own_pdc {
			txt = fmt.tprintf("PDC %.1f", own_pdc_ms)
		} else if has_comp_pdc {
			txt = fmt.tprintf("+%.1f ms", total_pdc_ms)
		}
		icon(c, {b.x + 2, b.y, 18, b.h}, .Clock, ink)
		label(c, {b.x + 20, b.y, b.w - 24, b.h}, txt, ink, .Small, true)
	} else {
		txt := "0ms"
		if dragging || has_manual {
			txt = fmt.tprintf("%+.0f", manual_ms)
		} else if has_own_pdc {
			txt = fmt.tprintf("%.1f", own_pdc_ms)
		} else if has_comp_pdc {
			txt = fmt.tprintf("+%.1f", total_pdc_ms)
		}
		label(c, b, txt, ink, .Small, true)
	}
}

@(private = "file")
draw_routing_cable :: proc(c: ^Canvas, x0, x1, y_top, y_dip: int, col: u32, thickness: f32) {
	steps :: 16
	cx := f64(x0 + x1) * 0.5
	px, py := x0, y_top
	for s in 1 ..= steps {
		t := f64(s) / f64(steps)
		u := 1.0 - t
		nx := int(math.round(u * u * f64(x0) + 2.0 * u * t * cx + t * t * f64(x1)))
		ny := int(math.round(u * u * f64(y_top) + 2.0 * u * t * f64(y_dip) + t * t * f64(y_top)))
		line(c, px, py, nx, ny, col, thickness)
		px, py = nx, ny
	}
}

@(private = "file")
draw_route_knob :: proc(c: ^Canvas, cx, cy, r: int, norm: f64, col: u32, hot: bool) {
	// 270-degree rotary dial arc (-225 deg to +45 deg), matching FL Studio routing send dials.
	start_ang := math.PI * 0.75
	sweep := math.PI * 1.5
	segs :: 12
	bg_col: u32 = c.theme.keyline if hot else c.theme.rule
	fill(c, {cx - 2, cy - 2, 4, 4}, col if hot else bg_col)
	for i in 0 ..< segs {
		t0 := f64(i) / f64(segs)
		t1 := f64(i + 1) / f64(segs)
		a0 := start_ang + t0 * sweep
		a1 := start_ang + t1 * sweep
		x0 := cx + int(math.round(math.cos(a0) * f64(r)))
		y0 := cy + int(math.round(math.sin(a0) * f64(r)))
		x1 := cx + int(math.round(math.cos(a1) * f64(r)))
		y1 := cy + int(math.round(math.sin(a1) * f64(r)))
		lit := t0 < clamp(norm, 0.0, 1.0)
		line(c, x0, y0, x1, y1, col if lit else bg_col, 2.0 if lit else 1.2)
	}
}

// Visual FL-style routing cable & send-knob rail beneath all mixer strips + Master.
// Shows what the selected channel routes into, cable strength, and draggable send-level dials.
@(private)
mixer_routing_rail :: proc(
	c: ^Canvas,
	e: ^Editor,
	ml: Mixer_Layout,
	ch: ^Mixer_Channel,
	vis_tracks: []int,
	a: ^Action,
) {
	rail := Box{SIDE + 10, ml.rail_y, ml.master_x + ml.master_w - (SIDE + 10), ml.rail_h}
	if rail.w <= 0 || rail.h < 16 {return}
	frame_box(c, rail, c.theme.bg, c.theme.rule)
	if ch.row < 0 {return}
	p := e.current.project

	// Locate the selected channel's X anchor on the routing rail (clamp to bank edge if scrolled off).
	src_x := SIDE + 14
	for col in 0 ..< ml.count {
		vi := ml.first + col
		if vi >= 0 && vi < len(vis_tracks) && vis_tracks[vi] == ch.row {
			parts := mixer_strip_parts(ml, col)
			src_x = parts.strip.x + parts.strip.w / 2
			break
		}
	}
	node_y := rail.y + 9
	dip_y := rail.y + rail.h - 2
	// Highlight source anchor under the selected strip.
	fill(c, {src_x - 3, node_y - 3, 7, 7}, c.theme.accent)

	// Draw cables + interactive rotary send/output dials under every visible destination strip.
	for col in 0 ..< ml.count {
		vi := ml.first + col
		if vi < 0 || vi >= len(vis_tracks) {continue}
		dst := vis_tracks[vi]
		if dst == ch.row {continue}
		parts := mixer_strip_parts(ml, col)
		dx := parts.strip.x + parts.strip.w / 2
		hit := Box{dx - 11, rail.y + 1, 22, rail.h - 2}
		hot := over(c, hit)
		send_idx := mix_send_index(p, ch, dst)
		if ch.output == dst {
			out_act := Action {
				op    = .MixDrag,
				row   = ch.row,
				delta = int(Mix_Op.Output_Level),
			}
			dragging := e.drag.action == out_act
			val :=
				mix_units({"output", "dB", -120, 0, 0}, f64(e.drag.value) / MIX_RESOLUTION) if dragging else p.tracks[ch.row].output_gain_db
			norm := clamp(mix_normal({"output", "dB", -120, 0, 0}, val), 0.0, 1.0)
			col_wire: u32 = c.theme.accent
			draw_routing_cable(c, src_x, dx, node_y, dip_y, col_wire, f32(1.2 + norm * 1.3))
			draw_route_knob(c, dx, node_y, 7, norm, col_wire, hot || dragging)
			if hot {a^ = out_act}
		} else if send_idx >= 0 {
			send_act := Action {
				op    = .MixDrag,
				row   = send_idx,
				delta = int(Mix_Op.Send_Level),
			}
			dragging := e.drag.action == send_act
			val :=
				mix_units(SEND_INFO, f64(e.drag.value) / MIX_RESOLUTION) if dragging else p.routes[send_idx].gain_db
			norm := clamp(mix_normal(SEND_INFO, val), 0.0, 1.0)
			col_wire: u32 = c.theme.accent if dragging else c.theme.positive
			draw_routing_cable(c, src_x, dx, node_y, dip_y, col_wire, f32(1.1 + norm * 1.2))
			draw_route_knob(c, dx, node_y, 7, norm, col_wire, hot || dragging)
			// 1-click unroute pill directly beside the send knob.
			unroute := Box{dx + 9, rail.y + 3, 13, rail.h - 6}
			uhot := over(c, unroute)
			label(c, unroute, "×", c.theme.warn if uhot else c.theme.soft, .Small, true)
			if uhot {
				a^ = mix_button(.Parallel, dst)
			} else if hot {
				a^ = send_act
			}
		} else {
			can_route := mix_route_status(e, ch, dst, .Parallel) == .Ready
			tri_col: u32 =
				c.theme.accent if (hot && can_route) else (c.theme.soft if can_route else c.theme.rule)
			tri(c, dx, node_y - 3, dx - 4, node_y + 4, dx + 4, node_y + 4, tri_col)
			if hot && can_route {a^ = mix_button(.Parallel, dst)}
		}
	}

	// Master destination cable + draggable output dial on the right side of the rail.
	mx := ml.master_x + ml.master_w / 2
	mhit := Box{mx - 14, rail.y + 1, 28, rail.h - 2}
	mhot := over(c, mhit)
	if ch.output < 0 {
		out_act := Action {
			op    = .MixDrag,
			row   = ch.row,
			delta = int(Mix_Op.Output_Level),
		}
		dragging := e.drag.action == out_act
		val :=
			mix_units({"output", "dB", -120, 0, 0}, f64(e.drag.value) / MIX_RESOLUTION) if dragging else p.tracks[ch.row].output_gain_db
		norm := clamp(mix_normal({"output", "dB", -120, 0, 0}, val), 0.0, 1.0)
		draw_routing_cable(c, src_x, mx, node_y, dip_y, c.theme.accent, f32(1.2 + norm * 1.3))
		draw_route_knob(c, mx, node_y, 7, norm, c.theme.accent, mhot || dragging)
		if mhot {a^ = out_act}
	} else {
		tri(
			c,
			mx,
			node_y - 3,
			mx - 4,
			node_y + 4,
			mx + 4,
			node_y + 4,
			c.theme.accent if mhot else c.theme.soft,
		)
		if mhot {a^ = mix_button(.Parallel, -1)}
	}
}
