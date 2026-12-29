package main

import "../../src/model"

Freeze_Tone :: enum u8 {
	None,
	Bypassed,
	Muted,
	Frozen,
	Stale,
}

Track_Freezes :: struct {
	tone:  Freeze_Tone,
	count: u8,
}

Freeze_Cache :: struct {
	current, muted: bit_set[0 ..< model.MAX_FREEZES;u32],
	tracks:         [model.MAX_ITEMS]Track_Freezes,
	indexed:        bool,
}

// The compile worker builds a small value index. Present replaces the
// whole index on every snapshot, even a reload at the same revision.
@(private)
index_freezes :: proc(p: ^model.Project) -> (cache: Freeze_Cache) {
	cache.indexed = true
	for &f, i in p.freezes {
		row := model.index(p.tracks, f.track)
		if row < 0 {continue}
		tone := Freeze_Tone.Stale
		if model.freeze_current(p, &f) {
			cache.current += {i}
			tone = .Frozen
		} else if model.freeze_presence(p, &f) == .Muted {
			cache.muted += {i}
			tone = .Muted
		}
		if f.bypassed {tone = .Bypassed}
		group := &cache.tracks[row]
		group.count += 1
		group.tone = max(group.tone, tone)
	}
	return
}

@(private)
freeze_indexed :: proc(e: ^Editor) -> ^Freeze_Cache {
	// Embedded views can provide a project without compiling an audio plan.
	if !e.freezes.indexed {e.freezes = index_freezes(e.current.project)}
	return &e.freezes
}

@(private)
freeze_ready :: proc(e: ^Editor, i: int) -> bool {
	return i in freeze_indexed(e).current
}

@(private)
freeze_label :: proc(e: ^Editor, i: int) -> string {
	if e.current.project.freezes[i].bypassed {return "Bypassed"}
	if !freeze_ready(e, i) {return "Muted" if i in e.freezes.muted else "Stale"}
	return "Frozen"
}

FREEZE_CHANGED :: "Controls changed. Recall the linked preset or save and link a new one."

@(private)
freeze_problem :: proc(e: ^Editor) -> string {
	b, p := &e.plugin, e.current.project
	i := plugin_source(e)
	if i < 0 ||
	   p.samples[i].kind != model.SOUND_MIDI ||
	   !plugin_ready(b) ||
	   !plugin_can_listen(b) ||
	   b.input != .Song {return "Choose a MIDI-only lane and its instrument."}
	if len(e.current.validated.manifest) == 0 {return "Reload this project before freezing."}
	sound := p.samples[i]
	row := model.index(p.plugin_presets, sound.preset)
	if row < 0 {return PRIMARY + "P   Choose a project preset and link it to this sound."}
	preset, page := &p.plugin_presets[row], b.page
	if page.capture != nil ||
	   page.preset.id != preset.id ||
	   page.reply.id != preset.class_id ||
	   page.reply.format != preset.format ||
	   page.preset.sha256 != preset.sha256 ||
	   len(page.state) != preset.bytes ||
	   len(page.state) == 0 {
		return PRIMARY + "P   Recall the linked preset before freezing."
	}
	if b.overrides != 0 {return FREEZE_CHANGED}
	f := model.freeze_index(p, plugin_audition_track(b), sound.id)
	if f >= 0 &&
	   !freeze_ready(e, f) &&
	   f in e.freezes.muted {return "Unmute a clip before reprinting."}
	if len(p.freezes) >= model.MAX_FREEZES && f < 0 {
		return "Thaw another lane first. The project has 32 frozen lanes."
	}
	return ""
}

@(private)
freeze_attach :: proc(e: ^Editor, job: ^Plugin_Job, path: string) {
	// submit_edit copies the filename, identifiers and stamp before the
	// plugin job and recalled page can retire. The write pins its own base.
	args := encode(struct {
		track, sample, preset, path: string,
		expected_revision:           int,
	}{job.track, job.lane, job.preset.id, path, job.revision})
	if !submit_edit(e, "lane_freeze", args, stamp = job.printed_stamp) {
		e.plugin.status = e.report
		return
	}
	plugin_close(e)
	on_edited(e, true, proc(e: ^Editor, _: bool) {
		notice(e, "Lane frozen   ·   MIDI kept   ·   Bypass or thaw in Source")
	})
}

@(private)
freeze_box :: proc(panel: Box) -> Box {
	return {panel.x + 658, panel.y + 499, 184, 32}
}

@(private)
freeze_button :: proc(c: ^Canvas, e: ^Editor, a: ^Action, panel: Box) {
	b, t := &e.plugin, c.theme
	r := freeze_box(panel)
	i := model.freeze_index(e.current.project, plugin_audition_track(b), plugin_audition_lane(b))
	if i >= 0 {
		ink :=
			t.dim if e.current.project.freezes[i].bypassed else t.accent if freeze_ready(e, i) else t.dim if i in e.freezes.muted else t.warn
		label(c, {r.x - 86, r.y, 82, r.h}, freeze_label(e, i), ink, .Caption, true)
	}
	enabled := plugin_song_problem(e, .Freeze) == ""
	hot := enabled && over(c, r)
	fill(c, r, t.hover if hot else t.armed if enabled else t.rule)
	ink := t.accent if enabled else t.disabled
	label(c, {r.x + 3, r.y, 97, r.h}, "Reprint" if i >= 0 else "Freeze lane", ink, .Bold, true)
	label(
		c,
		{r.x + 101, r.y, 78, r.h},
		PRIMARY + "Shift F",
		t.dim if enabled else t.disabled,
		.Small,
		true,
	)
	if hot {a^ = plugin_action(.FreezeLane)}
}

@(private)
freeze_selection :: proc(e: ^Editor) -> int {
	p, g := e.current.project, &e.grid
	if g.track == nil || g.row < 0 || g.row >= len(p.samples) {return -1}
	return model.freeze_index(p, g.track.id, p.samples[g.row].id)
}

@(private)
freeze_action :: proc(e: ^Editor, a: Action) {
	i := freeze_selection(e)
	if i < 0 || a.row != i || a.col != e.current.revision || channel_blocked(e) != "" {return}
	f := e.current.project.freezes[i]
	if a.op == .Thaw {
		if edit(e, encode(struct {
				op, track, sample: string,
			}{"lane.thaw", f.track, f.sample})) {
			on_edited(
				e,
				true,
				proc(e: ^Editor, _: bool) {notice(e, "Lane thawed   ·   MIDI and preset kept")},
			)
		}
		return
	}
	if a.grip != f.bypassed {return}
	if f.bypassed && !freeze_ready(e, i) {
		notice(e, "Stale print   ·   Reprint in Song before enabling", true)
		return
	}
	if edit(e, encode(struct {
			op, track, sample: string,
			bypassed:          bool,
		}{"lane.bypass", f.track, f.sample, !f.bypassed})) {
		on_edited(e, !f.bypassed, proc(e: ^Editor, off: bool) {
			notice(e, "Frozen audio bypassed" if off else "Frozen audio enabled")
		})
	}
}

// Reserve one row immediately above Song. In the shortest docks the
// actions share the Song row and its label becomes the lane status.
@(private)
freeze_inspector :: proc(c: ^Canvas, e: ^Editor, a: ^Action, song: ^Box, i: int, enabled: bool) {
	f := &e.current.project.freezes[i]
	t := c.theme
	on := !f.bypassed
	ready := freeze_ready(e, i)
	compact := song.y < 57
	y := song.y if compact else max(30, song.y - 30)
	height := 26 if compact else min(26, song.y - y - 3)
	width := song.w
	thaw := min(48, width / 3)
	toggle := min(62, width / 3 + 5)
	x := song.x + width - thaw - toggle - 4
	if compact {song.w = x - song.x - 4} else {
		ink := t.dim if !on || i in e.freezes.muted else t.accent if ready else t.warn
		state := freeze_label(e, i)
		if !on && x - song.x < 55 {state = "Off"}
		fitted_label(
			c,
			{song.x, y, x - song.x - 2, height},
			state,
			ink,
			.Caption if !on else .Bold,
		)
		if y >= 52 {
			text := e.grid.track.name
			col := t.dim
			if !ready && on && i not_in e.freezes.muted {
				text = "Audio export blocked"
				col = t.caution
			}
			fitted_label(c, {song.x, y - 24, width, 21}, text, col, .Caption)
		}
	}
	if width < 112 {return}
	for index in 0 ..< 2 {
		box := Box{x, y, toggle, height}
		text := "Bypass" if on else "Enable"
		if toggle < 52 {text = "Off" if on else "On"}
		ok := enabled && (on || ready)
		if index == 1 {
			box = {x + toggle + 4, y, thaw, height}
			text = "Thaw"
			ok = enabled
		}
		hot := ok && over(c, box)
		fill(c, box, t.hover if hot else t.rule)
		label(c, box, text, t.fg if ok else t.disabled, .Caption, true)
		if hot {
			a^ = {
				op   = .FreezeBypass if index == 0 else .Thaw,
				row  = i,
				col  = e.current.revision,
				grip = f.bypassed,
			}
		}
	}
}
