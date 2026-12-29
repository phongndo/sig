package main

import "../../src/model"
import "core:fmt"

// The mixer reads print metadata and the published plan only. Managing
// an existing print never scans for or opens the original plug-in.
@(private)
Source_Action :: enum {
	Show,
	Plugins,
	Bypass,
	Remove,
}

@(private)
source_state :: proc(
	c: ^Canvas,
	e: ^Editor,
	row, index: int,
) -> (
	title: string,
	ink: u32,
	detail: string,
) {
	if index <
	   0 {return "Source print", c.theme.dim, "Keep the original clips, fader, sends and inserts."}
	entry := e.current.project.prints[index]
	if entry.bypassed {return "Bypassed", c.theme.dim, "Playing the original clips. Enable to use the print."}
	if plan := e.current.plan; plan != nil {
		#partial switch plan.prints[row] {
		case .Active:
			return "Active", c.theme.accent, "Printed audio feeds the live insert rack."
		case .Bypassed:
			return "Bypassed", c.theme.dim, "Bypassed in this mix."
		case .Isolated:
			return "Isolated", c.theme.dim, "Listening to individual sounds skips the print."
		case .Muted:
			return "Muted", c.theme.dim, "The channel is silent in this mix."
		case .Stale:
			return "Stale", c.theme.caution, "Source changed. Reprint or bypass."
		case .Missing:
			return "Missing", c.theme.warn, "Print missing or unreadable. Reprint or bypass."
		}
	}
	return "Check print", c.theme.caution, "No playable plan. Bypass or remove the print."
}

@(private)
source_help :: proc(op: Source_Action) -> string {
	switch op {
	case .Show:
		return "Source before inserts   ·   P   View print, bypass or remove"
	case .Plugins:
		return "Listen to a trusted local effect before printing   ·   Enter"
	case .Bypass:
		return "Switch between original clips and the source print   ·   B"
	case .Remove:
		return(
			"Remove this print and play the original clips   ·   Delete   ·   Undo restores the print" \
		)
	}
	return ""
}

@(private)
source_action :: proc(e: ^Editor, ch: ^Mixer_Channel, op: Source_Action) {
	if op == .Show {mix_page(&e.mix, .Source); return}
	if e.mix.page != .Source || edit_busy(e) || record_busy(e) {return}
	if op == .Plugins {
		if why := print_target(e.current.project, ch.id); why != "" {notice(e, why, true); return}
		plugin_open(e)
		if e.plugin.active {e.plugin.input, e.plugin.scope, e.plugin.track = .Track, .Source, mix_id(ch.id)}
		return
	}
	p := e.current.project
	index := model.print_index(p, ch.id)
	if index < 0 {return}
	if op == .Bypass {
		edit(e, encode(struct {
				op, track: string,
				value:     bool,
			}{"print.bypass", ch.id, !p.prints[index].bypassed}))
	} else if op == .Remove {
		edit(e, encode(struct {
				op, track: string,
			}{"print.remove", ch.id}))
	}
}

@(private)
source_summary :: proc(c: ^Canvas, e: ^Editor, b: Box, ch: ^Mixer_Channel, a: ^Action) {
	if b.w < 24 {return}
	index := model.print_index(e.current.project, ch.id)
	title, ink, _ := source_state(c, e, ch.row, index)
	hot := over(c, b)
	fill(c, b, c.theme.hover if hot else c.theme.strip)
	icon(c, {b.x + 1, b.y, 22, b.h}, .Freeze, ink)
	if b.w > 56 {
		if index >= 0 {title = fmt.tprintf("Print  ·  %s", title)}
		fitted_label(
			c,
			{b.x + 25, b.y, b.w - 48, b.h},
			title,
			c.theme.fg if hot else ink,
			.Caption,
		)
		icon(c, {b.x + b.w - 22, b.y, 22, b.h}, .Right, ink)
	}
	if hot {a^ = mix_button(.Source, int(Source_Action.Show), ch.row)}
}

@(private)
source_panel :: proc(c: ^Canvas, e: ^Editor, header, body: Box, ch: ^Mixer_Channel, a: ^Action) {
	p := e.current.project
	index := model.print_index(p, ch.id)
	title, ink, detail := source_state(c, e, ch.row, index)
	label(c, {header.x + 31, header.y, header.w - 140, 30}, "Source print", c.theme.fg, .Bold)
	if index >=
	   0 {label(c, {header.x + header.w - 106, header.y, 106, 30}, title, ink, .Bold, true)}
	name, info := "Print an external effect", "Track → Source   ·   Listen before printing"
	bypass := "Bypass"
	if index >= 0 {
		print := p.prints[index]
		if print.bypassed {bypass = "Enable"}
		if i := model.index(p.plugin_presets, print.preset);
		   i >= 0 {name = p.plugin_presets[i].name}
		info = fmt.tprintf(
			"%.3f s   ·   48 kHz stereo   ·   Before inserts",
			f64(print.frames) / RATE,
		)
	}
	why := print_target(p, ch.id)
	if why != "" {detail = why; ink = c.theme.caution}
	fill(c, {body.x, body.y, body.w, 50}, c.theme.strip)
	fill(c, {body.x, body.y, 3, 50}, ink)
	fitted_label(c, {body.x + 12, body.y + 3, body.w - 18, 22}, name, c.theme.fg, .Bold)
	fitted_label(c, {body.x + 12, body.y + 25, body.w - 18, 22}, info, c.theme.dim, .Caption)
	fitted_label(c, {body.x + 6, body.y + 52, body.w - 12, 22}, detail, ink, .Caption)
	if body.h >= 136 {
		hint := "Enter   Plug-ins      Esc   Back"
		if index >= 0 {hint = fmt.tprintf("B   %s      Del   Remove      Esc   Back", bypass)}
		fitted_label(c, {body.x + 6, body.y + 111, body.w - 12, 20}, hint, c.theme.dim, .Small)
	}
	w := (body.w - 8) / 3
	for op, i in ([3]Source_Action{.Plugins, .Bypass, .Remove}) {
		if i > 0 && index < 0 {break}
		rect := Box{body.x + i * (w + 4), body.y + 78, w, 28}
		if index < 0 {rect.w = body.w}
		text := ([3]string{"Plug-ins", bypass, "Remove"})[i]
		glyphs := [3]Icon{.Gear, .Power, .Trash}
		glyph := glyphs[i]
		enabled := !edit_busy(e) && !record_busy(e) && (op != .Plugins || why == "")
		hot := enabled && over(c, rect)
		color := c.theme.fg if enabled else c.theme.disabled
		fill(c, rect, c.theme.hover if hot else c.theme.rule)
		if rect.w >= 96 {
			icon(c, {rect.x + 2, rect.y, 26, rect.h}, glyph, color)
			label(c, {rect.x + 30, rect.y, rect.w - 32, rect.h}, text, color, .Bold)
		} else if rect.w >=
		   58 {label(c, rect, text, color, .Caption, true)} else {icon(c, rect, glyph, color)}
		if hot {a^ = mix_button(.Source, int(op), ch.row)}
	}
}
