// Desktop Mixer Inspector panels for Custom DSP mode selector, Macro Control
// Surfaces + portable .sigrack Save/Load, Persistent Live VST3/CLAP Plug-in Slots,
// and Track Color / Collapsible Folder Groups.
package main

import "../../src/api"
import "../../src/model"
import "../../src/plugins"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"

@(private)
MACRO_INFO :: model.Parameter_Info{"macro", "0..1", 0.0, 1.0, 0.5}

@(private)
parse_hex_rgb :: proc(hex: string) -> (u32, bool) {
	if len(hex) != 7 || hex[0] != '#' {return 0, false}
	val, ok := strconv.parse_u64_of_base(hex[1:], 16)
	if !ok {return 0, false}
	return u32(val), true
}

@(private)
format_hex_rgb :: proc(rgb: u32) -> string {
	return fmt.tprintf("#%02x%02x%02x", (rgb >> 16) & 255, (rgb >> 8) & 255, rgb & 255)
}

@(private)
project_track_color :: proc(c: ^Canvas, p: ^model.Project, i: int) -> u32 {
	if p != nil && i >= 0 && i < len(p.tracks) {
		if hex := model.track_color_hex(p, p.tracks[i].id); hex != "" {
			if rgb, ok := parse_hex_rgb(hex); ok {return rgb}
		}
	}
	return track_color(c, i)
}

// Return true if track_id belongs to any currently collapsed Track_Group.
@(private)
track_hidden_by_group :: proc(p: ^model.Project, track_id: string) -> bool {
	if p == nil || len(p.track_groups) == 0 {return false}
	for g in p.track_groups {
		if !g.collapsed {continue}
		for tid in g.tracks {
			if tid == track_id {return true}
		}
	}
	return false
}

// Collect the visible track indices after applying collapsed folder groups.
@(private)
visible_mixer_tracks :: proc(p: ^model.Project, out: ^[model.MAX_ITEMS]int) -> int {
	if p == nil {return 0}
	n := 0
	for t, i in p.tracks {
		if track_hidden_by_group(p, t.id) {continue}
		out[n] = i
		n += 1
	}
	return n
}

@(private)
custom_dsp_mode_bar :: proc(c: ^Canvas, b: Box, fx: ^model.Effect, a: ^Action) {
	modes := [6]string{"Clip", "Tape", "Fold", "Crush", "Ring", "M/S"}
	assets := [6]string{":soft_clip", ":tape", ":wavefold", ":bitcrush", ":ring_mod", ":mid_side"}
	bw := max(36, (b.w - 20) / 6)
	for i in 0 ..< 6 {
		pb := Box{b.x + i * (bw + 4), b.y, bw, b.h}
		active := fx.asset == assets[i] || (i == 0 && fx.asset == "")
		hot := over(c, pb)
		frame_box(
			c,
			pb,
			c.theme.armed if active else (c.theme.hover if hot else c.theme.strip),
			c.theme.accent if active || hot else c.theme.rule,
		)
		label(c, pb, modes[i], c.theme.accent if active else c.theme.fg, .Small, true)
		if hot {a^ = mix_button(.Set_DSP_Mode, i)}
	}
}

@(private)
mix_macros_panel :: proc(c: ^Canvas, e: ^Editor, b: Box, ch: ^Mixer_Channel, a: ^Action) {
	p := e.current.project
	y := b.y
	row_h :: 32

	// Top action row: + Macro | Save .sigrack | Load .sigrack
	btn_w := max(60, (b.w - 8) / 3)
	add_b := Box{b.x, y, btn_w, 26}
	if action_button(c, add_b, .Plus, "+ Macro") {a^ = mix_button(.Add_Macro, ch.row)}
	save_b := Box{b.x + btn_w + 4, y, btn_w, 26}
	shot := over(c, save_b) && ch.row >= 0
	frame_box(
		c,
		save_b,
		c.theme.hover if shot else c.theme.strip,
		c.theme.accent if shot else c.theme.rule,
	)
	label(
		c,
		save_b,
		"Save Rack",
		c.theme.accent if shot else (c.theme.fg if ch.row >= 0 else c.theme.disabled),
		.Small,
		true,
	)
	if shot {a^ = mix_button(.Save_Rack, ch.row)}

	load_b := Box{b.x + 2 * (btn_w + 4), y, b.w - 2 * (btn_w + 4), 26}
	lhot := over(c, load_b) && ch.row >= 0
	frame_box(
		c,
		load_b,
		c.theme.hover if lhot else c.theme.strip,
		c.theme.accent if lhot else c.theme.rule,
	)
	label(
		c,
		load_b,
		"Load Rack",
		c.theme.accent if lhot else (c.theme.fg if ch.row >= 0 else c.theme.disabled),
		.Small,
		true,
	)
	if lhot {a^ = mix_button(.Load_Rack, ch.row)}
	y += 32

	// Track color swatch strip for quick orchestral section color-coding.
	if ch.row >= 0 {
		label(c, {b.x + 4, y, 54, 22}, "Color", c.theme.dim, .Small)
		n_swatches := min(len(c.theme.tracks), 8)
		sw := max(16, min(26, (b.w - 64) / max(1, n_swatches) - 3))
		for si in 0 ..< n_swatches {
			sb := Box{b.x + 58 + si * (sw + 3), y + 2, sw, 18}
			col := c.theme.tracks[si]
			hot := over(c, sb)
			frame_box(c, sb, col, c.theme.fg if hot else c.theme.rule)
			if hot {a^ = mix_button(.Set_Track_Color, ch.row, si)}
		}
		y += 28
	}

	// Render draggable Macro Control Surface sliders for this track (and global macros on Master).
	shown := 0
	for m, mi in p.macros {
		if ch.row >= 0 && m.track != ch.id && m.track != "" {continue}
		if ch.row < 0 && m.track != "" {continue}
		if y + row_h > b.y + b.h {break}
		title := fmt.tprintf("%s (%d)", m.name, len(m.targets))
		mix_control(c, e, {b.x, y, b.w - 28, row_h - 2}, title, .Macro_Value, mi, 0, a)
		if tool(c, {b.x + b.w - 26, y, 26, row_h - 2}, .Trash) {
			a^ = mix_button(.Remove_Macro, mi)
		}
		y += row_h
		shown += 1
	}
	if shown == 0 {
		label(
			c,
			{b.x + 6, y + 6, b.w - 12, 24},
			"No macros yet. Click + Macro or Save/Load Rack.",
			c.theme.soft,
			.Caption,
		)
	}
}

@(private)
mix_plugins_picker :: proc(c: ^Canvas, e: ^Editor, b: Box, ch: ^Mixer_Channel, a: ^Action) {
	items: []plugins.Descriptor
	if e.plugin.catalog != nil {items = e.plugin.catalog.catalog.items}
	if len(items) == 0 {
		label(
			c,
			{b.x + 8, b.y + 8, b.w - 16, 24},
			"No VST3/CLAP plug-ins scanned yet.",
			c.theme.dim,
			.Caption,
		)
		if action_button(c, {b.x + 8, b.y + 38, min(180, b.w - 16), 28}, .Plus, "Scan Plug-ins") {
			a^ = {
				op = .Plugin,
			}
		}
		return
	}
	row_h :: 30
	r := mixer_rows(&e.mix, b, row_h, len(items))
	if r.v == nil {return}
	d := rows_begin(c, r)
	for i in d.first ..< d.end {
		item := items[i]
		row := Box{b.x, d.y + (i - d.first) * row_h, d.w, row_h - 1}
		hot := over(c, row)
		fill(c, row, c.theme.focus if hot else c.theme.strip)
		fmt_tag := "CLAP" if item.format == .CLAP else ("VST3" if item.format == .VST3 else "AU")
		label(c, {row.x + 6, row.y, 40, row.h}, fmt_tag, c.theme.accent, .Small)
		fitted_label(c, {row.x + 48, row.y, row.w - 82, row.h}, item.name, c.theme.fg, .Body)
		icon(
			c,
			{row.x + row.w - 28, row.y, 24, row.h},
			.Plus,
			c.theme.accent if hot else c.theme.dim,
		)
		if hot {a^ = mix_button(.Slot_Insert, i)}
	}
	rows_end(c, r, d)
	mixer_list_pager(c, &e.mix, r, {b.x + b.w - 52, b.y - 34, 26, 30}, a)
}

@(private)
mix_rack_save_action :: proc(e: ^Editor, ch: ^Mixer_Channel) {
	if ch.row < 0 {return}
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	racks_dir := fmt.tprintf("%s/racks", e.root)
	_ = os.make_directory(racks_dir)
	path := fmt.tprintf("%s/%s.sigrack", racks_dir, ch.id)
	if os.exists(path) {_ = os.remove(path)}
	err := api.rack_save(e.current.project, ch.id, path, ch.name)
	if err != "" {
		notice(e, err, true)
	} else {
		notice(e, fmt.tprintf("Saved racks/%s.sigrack", ch.id), false)
	}
}

@(private)
mix_rack_load_action :: proc(e: ^Editor, ch: ^Mixer_Channel) {
	if ch.row < 0 {return}
	path := fmt.tprintf("%s/racks/%s.sigrack", e.root, ch.id)
	if !os.exists(path) {
		notice(e, fmt.tprintf("No saved rack at racks/%s.sigrack", ch.id), true)
		return
	}
	req := encode(struct {
		track, path:       string,
		expected_revision: int,
	}{ch.id, path, e.current.revision})
	if submit_edit(e, "rack_load", req) {
		notice(e, fmt.tprintf("Loaded racks/%s.sigrack", ch.id), false)
	}
}

@(private)
mix_slot_insert_from_catalog :: proc(e: ^Editor, ch: ^Mixer_Channel, catalog_idx: int) {
	if e.plugin.catalog == nil {return}
	items := e.plugin.catalog.catalog.items
	if catalog_idx < 0 || catalog_idx >= len(items) {return}
	item := items[catalog_idx]
	p := e.current.project
	base := "slot"
	slot_id := ""
	for n in 1 ..= 999 {
		cand := fmt.tprintf("%s_%d", base, n)
		if model.index(p.plugin_slots, cand) < 0 {slot_id = cand; break}
	}
	if slot_id == "" {return}
	fmt_str := "clap" if item.format == .CLAP else "vst3"
	role := "effect"
	if ch.row >= 0 &&
	   strings.contains(strings.to_lower(item.name, context.temp_allocator), "synth") {
		role = "instrument"
	}
	edit(e, encode(struct {
			op, id, track, name, role, format, module_path, class_id: string,
			multi_out_bus:                                            int,
		} {
			"plugin_slot.insert",
			slot_id,
			ch.id,
			item.name,
			role,
			fmt_str,
			item.path,
			item.basename,
			0,
		}))
	mix_page(&e.mix, .Channel)
}

@(private)
mix_add_default_macro :: proc(e: ^Editor, ch: ^Mixer_Channel) {
	p := e.current.project
	mid := ""
	for n in 1 ..= 999 {
		cand := fmt.tprintf("macro_%d", n)
		if model.index(p.macros, cand) < 0 {mid = cand; break}
	}
	if mid == "" {return}
	mname := fmt.tprintf("Macro %d", len(p.macros) + 1)
	edit(e, encode(struct {
			op, id, name, track: string,
			value:               f64,
			bipolar:             bool,
		}{"macro.set", mid, mname, ch.id, 0.5, false}))
}
