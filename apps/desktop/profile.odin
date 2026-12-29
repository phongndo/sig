package main

import "../../src/config"
import pref "../../src/preferences"
import ws "../../src/workspace"
import "core:fmt"
import vm "core:mem/virtual"
import "core:strings"
import "core:thread"

// Only the editor thread swaps generations. Each worker sees private input
// and one immutable path, never an Editor, a project or a playback plan.
Profile_Loader :: struct {
	current, pending: ^Profile_Generation,
	worker:           ^thread.Thread,
	home, path:       string,
	source_stamp:     File_Stamp,
	preview, hidden:  bool,
}

Profile_Generation :: struct {
	memory:                                                vm.Arena,
	home, preview_path:                                    string,
	profile:                                               ^config.Profile,
	settings:                                              pref.Settings,
	keys:                                                  pref.Keymap,
	theme:                                                 pref.Theme,
	layout:                                                ws.Workspace,
	settings_stamp, keys_stamp, theme_stamp, layout_stamp: File_Stamp,
	error:                                                 string,
}

@(private)
release_profile :: proc(g: ^Profile_Generation) {
	if g == nil {return}
	vm.arena_destroy(&g.memory)
	free(g)
}

@(private)
read_profile :: proc(g: ^Profile_Generation) {
	context.allocator = vm.arena_allocator(&g.memory)
	if g.preview_path != "" {
		g.profile, g.error = config.preview(g.preview_path)
	} else {
		g.profile, g.error = config.load(g.home)
	}
	if g.error != "" {return}
	p := g.profile
	// Observe file identity before reading. An overlapping external edit is
	// picked up on the next poll, even if it arrived during compilation.
	g.settings_stamp = stamp(pref.settings_file(p.dir))
	g.keys_stamp = stamp(pref.key_path(p.dir))
	g.theme_stamp = stamp(pref.theme_file(p.dir))
	g.layout_stamp = stamp(pref.workspace_path(p.layouts))
	g.settings, g.error = pref.load_settings_at(p.dir, &p.settings)
	if g.error != "" {return}
	g.keys, g.error = pref.load_keys(p.dir, &p.keys)
	if g.error != "" {return}
	g.theme, g.error = pref.load_theme_at(p.dir, &p.theme)
	if g.error != "" {return}
	g.layout, g.error = config.resolve(p, pref.CURRENT)
}

@(private)
join_profile :: proc(l: ^Profile_Loader) {
	if l.worker == nil {return}
	thread.join(l.worker)
	thread.destroy(l.worker)
	l.worker = nil
}

close_profile :: proc(l: ^Profile_Loader) {
	join_profile(l)
	release_profile(l.pending)
	release_profile(l.current)
	delete(l.home)
	delete(l.path)
	l^ = {}
}

@(private)
profile_job :: proc(l: ^Profile_Loader) -> ^Profile_Generation {
	g := new(Profile_Generation)
	if l.preview {g.preview_path = l.path} else {g.home = l.home}
	return g
}

@(private)
bind_profile :: proc(c: ^Canvas, e: ^Editor, g: ^Profile_Generation) {
	st := &e.space
	p := g.profile
	old := st.loader.current
	defer release_profile(old)
	st.loader.current = g
	st.profile = p
	st.panels = {}
	st.block_scroll = {}
	for &panel, i in p.panels {st.panels[i] = &panel}
	delete(st.dir)
	delete(st.path)
	delete(st.theme_path)
	st.dir = "" if st.loader.hidden else strings.clone(p.layouts)
	st.path = pref.workspace_path(p.layouts)
	st.theme_path = pref.theme_file(p.dir)
	st.layout_stamp, st.theme_stamp = g.layout_stamp, g.theme_stamp
	st.colors = {
		current = g.theme,
		loaded  = true,
	}
	c.theme = g.theme
	keys := &e.shortcuts
	delete(keys.dir)
	delete(keys.path)
	keys.dir = strings.clone(p.dir)
	keys.path = pref.key_path(p.dir)
	keys.stamp = g.keys_stamp
	shortcuts_apply(keys, g.keys)
	settings := &e.settings
	delete(settings.dir)
	delete(settings.path)
	settings.dir = strings.clone(p.dir)
	settings.path = pref.settings_file(p.dir)
	settings.version = g.settings_stamp
	use_layout(e, g.layout)
	if old == nil {
		install_preferences(e, &g.settings)
	} else {
		notice(e, "Workspace configuration reloaded")
		settings_publish(e, &g.settings)
	}
}

// Explicit previews ignore user storage, and never persist UI state. When
// an installed file fails at startup leave the editor usable with defaults.
// Resolve settings once so the launch path and the editor see the same
// Lua generation and user overrides. Bind it only after opening the window.
initial_profile :: proc(
	e: ^Editor,
	hidden: bool,
	preview: string,
	home: string,
) -> ^Profile_Generation {
	l := &e.space.loader
	l.hidden = hidden
	l.preview = preview != ""
	l.home = strings.clone(home)
	l.path = strings.clone(preview) if l.preview else pref.source_path(home)
	l.source_stamp = stamp(l.path)
	g := profile_job(l)
	read_profile(g)
	if g.error != "" {
		notice(e, fmt.tprintf("Configuration  ·  %s", g.error), true)
		release_profile(g)
		if l.preview {return nil}
		g = new(Profile_Generation)
		{
			context.allocator = vm.arena_allocator(&g.memory)
			g.profile = config.unconfigured(l.home)
			g.layout = ws.preset(.Studio)
			g.theme, g.keys, g.settings = g.profile.theme, g.profile.keys, g.profile.settings
		}
	}
	return g
}

open_profile :: proc(c: ^Canvas, e: ^Editor, hidden: bool, preview: string, home: string) -> bool {
	g := initial_profile(e, hidden, preview, home)
	if g == nil {return false}
	bind_profile(c, e, g)
	return true
}

// Called by the existing editor poll. Invalid or superseded candidates are
// discarded in full. Only device changes must wait for playback to stop.
poll_profile :: proc(c: ^Canvas, e: ^Editor) -> bool {
	l := &e.space.loader
	if l.path == "" || l.hidden {return false}
	if l.worker != nil {
		if !thread.is_done(l.worker) {return false}
		join_profile(l)
	}
	observed := stamp(l.path)
	if observed != l.source_stamp {
		release_profile(l.pending)
		l.pending = profile_job(l)
		l.source_stamp = observed
		l.worker = thread.create_and_start_with_poly_data(l.pending, read_profile)
		if l.worker == nil {
			release_profile(l.pending)
			l.pending = nil
			notice(e, "Cannot start configuration reload", true)
			return true
		}
		return false
	}
	if l.pending == nil {return false}
	g := l.pending
	if g.error != "" {
		notice(e, fmt.tprintf("Configuration  ·  %s", g.error), true)
		release_profile(g)
		l.pending = nil
		return true
	}
	if (settings_live_changed(&e.settings.current, &g.settings) ||
		   e.settings.current.midi_input != g.settings.midi_input) &&
	   settings_waiting(e) {return false}
	l.pending = nil
	bind_profile(c, e, g)
	return true
}

profile_settings :: proc(e: ^Editor) -> ^pref.Settings {
	if e.space.profile == nil {return nil}
	return &e.space.profile.settings
}

profile_keys :: proc(e: ^Editor) -> ^pref.Keymap {
	if e.space.profile == nil {return nil}
	return &e.space.profile.keys
}

profile_layout :: proc(st: ^Studio, name: string) -> (ws.Workspace, string) {
	if st.profile == nil {return pref.resolve(st.dir, name)}
	return config.resolve(st.profile, name)
}
