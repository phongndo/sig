// Browsing project metadata never opens a plug-in or reads a state file.
// Store only indices for a pinned revision and fixed-size copies of text.
package main

import lib "../../src/library"
import "../../src/model"
import "../../src/plugins"
import "core:fmt"
import vm "core:mem/virtual"
import "core:strings"
import "core:sync"
import s "vendor:sdl3"

Preset_Mode :: enum {
	Closed,
	Browse,
	Capture,
	Edit,
	Remove,
}

Preset_Bank :: struct {
	mode:                                   Preset_Mode,
	query, name:                            Rename,
	track, selected:                        Mixer_Id,
	first, row, count:                      int,
	matches:                                [model.MAX_PLUGIN_PRESETS]int,
	viewport:                               List_Scroll,
	saving, from_browser, pending, confirm: bool,
	live:                                   [32]byte,
}

@(private)
preset_rows :: proc(panel: Box, bank: ^Preset_Bank) -> List_Rows {
	view := Box{panel.x + PLUGIN_SPLIT + 8, panel.y + 126, 574, 8 * 31}
	return {view, 31, bank.count, &bank.first, &bank.viewport}
}

@(private)
preset_selected :: proc(e: ^Editor) -> ^model.Plugin_Preset {
	bank := &e.plugin.bank
	if !plugin_current(e) || bank.row < 0 || bank.row >= bank.count {return nil}
	items := e.current.project.plugin_presets
	idx := bank.matches[bank.row]
	if idx < 0 || idx >= len(items) {return nil}
	return &items[idx]
}

@(private)
preset_filter :: proc(e: ^Editor, keep := "") {
	bank := &e.plugin.bank
	bank.first, bank.count, bank.row, bank.viewport = 0, 0, 0, {}
	if !plugin_current(e) {return}
	p := e.current.project
	query := rename_text(&bank.query)
	for v, i in p.plugin_presets {
		if query != "" {
			track := ""
			if n := model.index(p.tracks, v.track); n >= 0 {track = p.tracks[n].name}
			info := fmt.tprintf("%s %s %s %s %s", v.name, track, v.format, v.class_id, v.id)
			if !lib.matches({path = info}, query) {continue}
		}
		if v.id == keep {bank.row = bank.count}
		bank.matches[bank.count] = i
		bank.count += 1
	}
	if keep != "" {rows_reveal(preset_rows({}, bank), bank.row)}
}

@(private)
preset_compatible :: proc(e: ^Editor) -> bool {
	v := preset_selected(e)
	b := &e.plugin
	item := plugin_item(b)
	if v == nil || item == nil || plugins.format_name(item.format) != v.format {return false}
	// For an unopened module, inspection in a child is the only way to
	// check class membership. Always pass the exact class to the child.
	if !plugin_ready(b) {return true}
	if b.page.reply.id == v.class_id {return true}
	for cl in b.page.reply.classes {if cl.id == v.class_id {return true}}
	return false
}

// Resolving a link reads only the pinned document. Never infer a module
// path from the saved class, even if just one installed file has its format.
@(private)
preset_sound :: proc(e: ^Editor) -> ^model.Sample {
	if !plugin_current(e) {return nil}
	i := plugin_source(e)
	if i < 0 {return nil}
	sound := &e.current.project.samples[i]
	return sound if sound.kind == model.SOUND_MIDI else nil
}

@(private)
preset_browse :: proc(e: ^Editor) {
	b := &e.plugin
	b.controls, b.status = true, {}
	b.bank = {
		mode = .Browse,
		query = {active = true},
	}
	keep := ""
	if sound := preset_sound(e); sound != nil {keep = sound.preset}
	if plugin_ready(b) && b.page.preset.id != "" {keep = b.page.preset.id}
	preset_filter(e, keep)
}

@(private)
preset_link :: proc(e: ^Editor) {
	b := &e.plugin
	sound, v := preset_sound(e), preset_selected(e)
	if sound == nil || v == nil || record_busy(e) {return}
	target := v.id if sound.preset != v.id else ""
	b.bank.saving = true
	ok := edit(e, encode(struct {
			op, sample, preset: string,
		}{"sound.preset", sound.id, target}))
	if !ok || !edit_busy(e) {preset_finished(e, ok)}
}

@(private)
preset_back :: proc(b: ^Plugin_Browser) {
	bank := &b.bank
	b.status = {}
	if bank.mode == .Browse || bank.mode == .Capture && !bank.from_browser {
		b.bank = {}
		b.controls = plugin_ready(b)
	} else {
		bank.mode, bank.live = .Browse, {}
		b.controls = true
	}
}

@(private)
preset_capture :: proc(e: ^Editor) {
	b := &e.plugin
	bank := &b.bank
	if !plugin_ready(b) || !plugin_current(e) {return}
	if len(e.current.project.plugin_presets) >= model.MAX_PLUGIN_PRESETS {
		notice(&b.status, "Project is full. Remove a preset first.", true)
		return
	}
	if monitor_view(e).audition {
		notice(&b.status, "Stop listening before saving a preset", true)
		return
	}
	bank.live = {}
	if monitor_view(e).active {
		if e.monitor.job == nil || e.monitor.stopping || !e.monitor.ready {
			notice(&b.status, "Wait for the live instrument", true)
			return
		}
		monitor_panic(e)
		bank.live = e.monitor.job.region.name
	}
	bank.pending = false
	bank.from_browser = bank.mode == .Browse
	bank.mode, b.controls, b.status = .Capture, true, {}
	bank.track = {}
	if b.input == .Track &&
	   b.scope ==
		   .Source {bank.track = b.track} else if e.grid.track != nil {bank.track = mix_id(e.grid.track.id)}
	bank.name = {
		active = true,
	}
	rename_input(&bank.name, b.page.reply.name)
	bank.name.selected = true
}

@(private)
preset_finished :: proc(e: ^Editor, ok: bool) {
	b := &e.plugin
	bank := &b.bank
	bank.saving = false
	if !ok {
		notice(&b.status, string(e.hint[:e.hint_size]), true)
		return
	}
	b.revision, b.inode, b.modified = e.current.revision, e.inode, e.modified
	plugin_unstage(b)
	if bank.mode == .Browse {
		// Linking changes no rows, so retain the active query, viewport
		// and both selections. Loading a module remains a separate action.
		if sound := preset_sound(e); sound != nil {
			text := "Unlinked from " if sound.preset == "" else "Linked to "
			notice(&b.status, fmt.tprint(text, sound.name, sep = ""))
		}
		return
	}
	if bank.mode == .Capture {
		page := b.page
		alloc := vm.arena_allocator(&page.capture.arena)
		page.preset = {
			id   = strings.clone(listen_id(&bank.selected), alloc),
			name = strings.clone(strings.trim_space(rename_text(&bank.name)), alloc),
		}
		// The committed preset owns the exact captured bytes. Keep a copy
		// of the proof beyond this snapshot. The print worker still opens
		// the project preset and compares every byte before launching.
		saved := e.current.project.plugin_presets
		if i := model.index(saved, page.preset.id); i >= 0 && page.reply.has_audio_input {
			v := saved[i]
			page.preset.class_id, page.preset.format = page.reply.id, page.reply.format
			page.preset.sha256, page.preset.bytes = strings.clone(v.sha256, alloc), v.bytes
		}
		page.state_path = page.preset.name
		parameters := page.reply.state_kind != "native"
		b.bank = {}
		b.controls = plugin_ready(b)
		notice(
			&b.status,
			"Saved writable parameters only" if parameters else "Preset saved in project",
		)
		return
	}
	removed, row := bank.mode == .Remove, bank.row
	preset_back(b)
	preset_filter(e, listen_id(&bank.selected))
	if removed && bank.count > 0 {
		bank.row = min(row, bank.count - 1)
		rows_reveal(preset_rows({}, bank), bank.row)
	}
	notice(&b.status, "Preset removed" if removed else "Changes saved")
}

// The state was captured and verified in a worker. Hand its memory to the
// same serialized writer as every other document edit. A closing panel
// relinquishes its status display, never an already submitted write.
@(private)
preset_store :: proc(e: ^Editor, job: ^Plugin_Job) {
	b := &e.plugin
	bank := &b.bank
	if sync.atomic_load(&job.cancel) || !b.active || bank.mode != .Capture {return}
	if job.capture == nil || len(job.capture.bytes) == 0 {
		notice(&b.status, "No plug-in state was captured", true)
		return
	}
	// Keep the sound just played, including controls that exist only
	// inside the child. A failed project write can retry this exact capture.
	page := b.page
	plugin_unstage(b)
	free_capture(page.capture)
	page.capture, job.capture = job.capture, nil
	page.preset = {}
	page.state, page.state_path = page.capture.bytes, "Captured sound · unsaved"
	page.reply.state_kind = job.reply.state_kind
	b.overrides = 0
	for &p, i in page.reply.parameters {if p.writable {p.value = b.values[i]}}
	bank.pending, bank.live = true, {}
	preset_write(e)
}

@(private)
preset_write :: proc(e: ^Editor) {
	b := &e.plugin
	bank := &b.bank
	if !plugin_current(e) || edit_busy(e) {
		notice(&b.status, "Project changed. Reopen Plug-ins to save.", true)
		return
	}
	id := fresh_id(e.current.project.plugin_presets, "preset", b.revision)
	name := strings.trim_space(rename_text(&bank.name))
	track := listen_id(&bank.track)
	args := ""
	if track == "" {
		args = encode(struct {
			id, name:          string,
			expected_revision: int,
		}{id, name, b.revision})
	} else {
		args = encode(struct {
			id, name, track:   string,
			expected_revision: int,
		}{id, name, track, b.revision})
	}
	bank.saving, bank.selected = true, mix_id(id)
	ok := submit_edit(e, "preset_import", args, b.page.capture)
	if !ok || !edit_busy(e) {preset_finished(e, ok)}
}

@(private)
preset_accept :: proc(e: ^Editor) {
	b := &e.plugin
	bank := &b.bank
	name := strings.trim_space(rename_text(&bank.name))
	if bank.mode != .Remove && !model.valid_name(name) {
		notice(&b.status, "Enter a preset name", true)
		return
	}
	if bank.mode == .Capture {
		if !plugin_ready(b) {return}
		if bank.pending {preset_write(e); return}
		if bank.live != {} {
			if err := monitor_save(e, bank.live, "", true); err != "" {
				if !monitor_view(e).active ||
				   e.monitor.job == nil ||
				   e.monitor.job.region.name != bank.live {preset_back(b)}
				notice(&b.status, err, true)
			}
			return
		}
		job := plugin_configure(b, .Save)
		if job == nil {return}
		job.capture = new_capture()
		plugin_launch(e, job)
		return
	}
	v := preset_selected(e)
	if v == nil || v.id != listen_id(&bank.selected) {return}
	commands := ""
	if bank.mode == .Remove {
		commands = encode(struct {
			op, id: string,
		}{"preset.remove", v.id})
	} else if bank.mode == .Edit {
		if name != v.name {
			commands = encode(struct {
				op, id, name: string,
			}{"preset.rename", v.id, name})
		}
		if track := listen_id(&bank.track); v.track != track {
			assign := encode(struct {
				op, id, track: string,
			}{"preset.assign", v.id, track})
			commands = fmt.tprintf("%s,%s", commands, assign) if commands != "" else assign
		}
	}
	if commands == "" {preset_back(b); return}
	bank.saving = true
	ok := edit(e, commands)
	if !ok || !edit_busy(e) {preset_finished(e, ok)}
}

@(private)
preset_action :: proc(e: ^Editor, cmd: Plugin_Cmd, delta := 0) {
	b := &e.plugin
	bank := &b.bank
	if !b.active || b.choosing || b.dragging || b.job != nil || bank.saving {return}
	if bank.confirm && cmd != .PresetRecall {
		bank.confirm = false
		if cmd == .PresetBack {return}
	}
	if cmd == .PresetBack || cmd == .PresetToggle && bank.mode == .Browse {
		preset_back(b)
		return
	}
	if !plugin_current(e) || edit_busy(e) {
		notice(&b.status, "Project changed. Reopen Plug-ins to refresh.", true)
		return
	}
	if bank.mode == .Closed || bank.mode == .Browse {
		if !plugin_number_done(b) {return}
		if cmd == .PresetCapture {preset_capture(e); return}
		if cmd == .PresetToggle {
			monitor_panic(e)
			preset_browse(e)
			return
		}
	}
	if bank.mode == .Closed {return}
	b.status = {}
	if bank.mode != .Browse {
		if cmd == .PresetAccept {preset_accept(e); return}
		if bank.mode == .Remove {return}
		if cmd == .PresetName {bank.name.selected = true}
		if cmd == .PresetTrack {
			tracks := e.current.project.tracks
			n := len(tracks) + 1
			next := (model.index(tracks, listen_id(&bank.track)) + 1 + clamp(delta, -1, 1) + n) % n
			bank.track = mix_id(tracks[next - 1].id) if next > 0 else Mixer_Id{}
		}
		return
	}
	b.controls = true
	#partial switch cmd {
	case .PresetSearch:
	case .PresetClear:
		bank.query = {
			active = true,
		}
		preset_filter(e)
	case .PresetSelect:
		if delta >= 0 && delta < bank.count {bank.row = delta}
	case .PresetLink:
		preset_link(e)
	case .PresetEdit, .PresetDelete:
		v := preset_selected(e)
		if v == nil {return}
		if cmd == .PresetDelete && model.preset_in_use(e.current.project, v.id) {
			notice(
				&b.status,
				"Unlink MIDI sounds and remove source prints using this preset first",
				true,
			)
			return
		}
		bank.selected, bank.track = mix_id(v.id), mix_id(v.track)
		bank.name = {
			active = true,
		}
		rename_input(&bank.name, v.name)
		bank.name.selected = true
		bank.mode = .Edit if cmd == .PresetEdit else .Remove
	case .PresetRecall:
		v := preset_selected(e)
		if v == nil {return}
		if !preset_compatible(e) {
			notice(&b.status, "Select a matching plug-in on the left", true)
			return
		}
		// A scan automatically selects its first file. Never execute that
		// unverified candidate on a single Enter press in the preset list.
		if !plugin_ready(b) && !bank.confirm {
			bank.confirm = true
			return
		}
		bank.confirm = false
		plugin_inspect(e, v.class_id, "", v)
	}
}

@(private)
preset_text :: proc(e: ^Editor, text: string, backspace := false, select_all := false) {
	b := &e.plugin
	bank := &b.bank
	if bank.saving || bank.mode == .Remove || !plugin_current(e) {return}
	bank.confirm = false
	field := &bank.name
	if bank.mode == .Browse {field = &bank.query if b.controls else &b.files.query}
	if select_all {field.selected = true; return}
	if backspace {rename_backspace(field)} else {rename_input(field, text)}
	b.status = {}
	if bank.mode != .Browse {return}
	if b.controls {preset_filter(e)} else {
		monitor_stop(e)
		plugin_filter(b, false)
	}
}

@(private)
preset_key :: proc(e: ^Editor, event: s.KeyboardEvent) {
	b := &e.plugin
	bank := &b.bank
	if bank.saving {return}
	if event.key != s.K_RETURN && event.key != s.K_KP_ENTER {bank.confirm = false}
	if event.key == s.K_BACKSPACE {preset_text(e, "", true); return}
	if event.mod & (s.KMOD_GUI | s.KMOD_CTRL) != {} {
		if bank.mode == .Browse &&
		   b.controls &&
		   event.key == s.K_J &&
		   !event.repeat {preset_action(e, .PresetLink)}
		if event.key == s.K_A {preset_text(e, "", false, true)}
		if event.key == s.K_V && !event.repeat && e.window != nil {
			if text := s.GetClipboardText(); text != nil {
				defer s.free(text)
				preset_text(e, string(cstring(text)))
			}
		}
		return
	}
	if bank.mode != .Browse {
		switch event.key {
		case s.K_LEFT, s.K_RIGHT:
			preset_action(e, .PresetTrack, 1 if event.key == s.K_RIGHT else -1)
		case s.K_RETURN, s.K_KP_ENTER:
			if !event.repeat {preset_action(e, .PresetAccept)}
		}
		return
	}
	switch event.key {
	case s.K_TAB:
		b.controls = !b.controls
	case s.K_F2, s.K_DELETE:
		if b.controls &&
		   !event.repeat {preset_action(e, .PresetEdit if event.key == s.K_F2 else .PresetDelete)}
	case s.K_RETURN, s.K_KP_ENTER:
		if event.repeat {return}
		if b.controls {preset_action(e, .PresetRecall)} else {b.controls = true}
	case s.K_UP, s.K_DOWN, s.K_PAGEUP, s.K_PAGEDOWN, s.K_HOME, s.K_END:
		rows := preset_rows({}, bank) if b.controls else plugin_rows({}, b, false)
		row := bank.row if b.controls else b.files.row
		dir := -1 if event.key == s.K_UP || event.key == s.K_PAGEUP || event.key == s.K_HOME else 1
		if event.key == s.K_PAGEUP || event.key == s.K_PAGEDOWN {dir *= rows.view.h / rows.step}
		if event.key == s.K_HOME || event.key == s.K_END {dir *= rows.count}
		target := rows_key_target(rows, row, dir)
		if b.controls {
			bank.row = clamp(target, 0, max(0, bank.count - 1))
			rows_reveal(rows, bank.row)
		} else {
			plugin_move(e, false, target - row)
		}
	}
}
