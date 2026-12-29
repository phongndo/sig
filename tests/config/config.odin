package config_test

import "../../src/config"
import pref "../../src/preferences"
import ws "../../src/workspace"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

EXAMPLE :: #load("../../examples/config.lua", string)
load_text :: proc(s: string) -> (^config.Config, string) {return config.compile(
		transmute([]byte)s,
	)}

@(test)
native_tree :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	p, err := config.from_source("", transmute([]byte)string(EXAMPLE))
	if !testing.expectf(t, err == "", "%s", err) {return}
	testing.expect_value(t, p.settings.new_velocity, 103)
	testing.expect_value(t, p.theme.accent, u32(0x78cff8))
	testing.expect_value(t, p.workspace, "produce")
	testing.expect(t, p.panels[0].id == "deck" && p.panels[0].root.kind == .Column)
	testing.expect_value(
		t,
		p.panels[0].root.children[2].children[0].command,
		pref.Key_Command.TransportPlay,
	)
	binding, ok := pref.parse_chord("Mod+Shift+Y")
	testing.expect(t, ok && p.keys[.NotesLegato] == binding)
	tree, why := config.resolve(p, pref.CURRENT)
	testing.expectf(t, why == "" && ws.valid(&tree), "%s", why)
	i, _, exists := ws.find(&tree, .Roll)
	testing.expect(t, exists && tree.nodes[i].active == .Roll)
	testing.expect(t, config.bound(&tree, p.panels) && !config.bound(&tree, nil))
	names, issue := config.names(p)
	testing.expectf(
		t,
		issue == "" && len(names) == 2 && names[0] == "balance" && names[1] == "produce",
		"%v %s",
		names,
		issue,
	)
}

@(test)
binding_before_new_menus :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	c, err := load_text("return sig.config{keys={['notes.legato']='Mod+Shift+N'}}")
	if !testing.expect(t, err == "" && c != nil, err) {return}
	testing.expect(
		t,
		c.keys[.FileTemplate] == {} &&
		c.keys[.NotesLegato] == pref.key_info(.FileTemplate).default,
	)
	_, err = load_text(
		"return sig.config{keys={['file.new_from_template']='Mod+Shift+N', ['notes.legato']='Mod+Shift+N'}}",
	)
	testing.expect(t, err != "")
	c, err = load_text(
		"return sig.config{keys={['notes.legato']='Mod+0', ['notes.reverse']='Mod+Shift+0'}}",
	)
	if !testing.expect(t, err == "" && c != nil, err) {return}
	testing.expect(t, c.keys[.ViewFitSong] == {} && c.keys[.ViewFitSelection] == {})
	testing.expect_value(t, c.keys[.NotesLegato], pref.key_info(.ViewFitSong).default)
	testing.expect_value(t, c.keys[.NotesReverse], pref.key_info(.ViewFitSelection).default)
}

@(test)
invalid_source :: proc(t: ^testing.T) {
	for bad in ([]string{"return {version = 2}", "return sig.config{audio=true}", "return os.execute('')", "return sig.config{settings={new_velocity=0}}", "return sig.config{settings={new_velocity='100'}}", "return sig.config{settings={bpm=99}}", "return sig.config{keys={bad='Y'}}", "return sig.config{keys={['notes.legato']='Space'}}", "return sig.config{theme={accent='#oops'}}", "return sig.config{panels={mixer={}}}", "return sig.config{panels={custom1={}}}", "return sig.config{workspace='unknown'}", "return sig.config{workspaces={current='sounds'}}", "return sig.config{workspaces={other='missing'}}", "return sig.config{workspaces={other=sig.layout.tabs({'sounds','sounds'})}}", "return sig.config{workspaces={other=sig.layout.tabs({'mixer'},'roll')}}", "return sig.config{workspaces={other=sig.layout.horizontal(1,'roll','mixer')}}", "return sig.config{workspaces={other=sig.layout.horizontal(-.5,'roll','mixer')}}", "return sig.config{panels={deck=sig.ui.panel('Deck',sig.ui.control('project'))}}", "return sig.config{panels={deck=sig.ui.panel('Deck',sig.ui.button('missing'))}}"}) {
		arena: vm.Arena
		defer vm.arena_destroy(&arena)
		context.allocator = vm.arena_allocator(&arena)
		s, err := load_text(bad)
		testing.expectf(t, s == nil && err != "", "accepted %s", bad)
	}
}

@(test)
isolate_edits :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	dir, err := os.mkdir_temp("", "sig-config-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(dir)
	initial, why := config.load(dir)
	if !testing.expectf(
		t,
		why == "" && initial.dir == dir && initial.revision == "none",
		"%s",
		why,
	) {return}
	_, why = pref.patch_settings_at(dir, []pref.Setting_Change{{"preview_gain_db", "-13"}})
	testing.expect_value(t, why, "")
	source := transmute([]byte)string(EXAMPLE)
	id, issue := pref.publish_source(dir, source, "none", config.MAX_BYTES)
	if !testing.expectf(t, issue == "" && len(id) == 64, "%s", issue) {return}
	p, problem := config.load(dir)
	if !testing.expectf(
		t,
		problem == "" && p.revision == id && p.dir != dir,
		"%s",
		problem,
	) {return}
	testing.expect(t, p.settings.preview_gain_db == -13 && p.settings.new_velocity == 103)
	v: pref.Settings
	v, why = pref.patch_settings_at(
		p.dir,
		[]pref.Setting_Change{{"new_velocity", "50"}},
		nil,
		&p.settings,
	)
	testing.expectf(t, why == "" && v.preview_gain_db == -13 && v.new_velocity == 50, "%s", why)
	before, _ := pref.load_settings_at(dir)
	testing.expect(t, before.new_velocity != 50)
	fresh := transmute([]byte)string("return sig.config {}")
	old, fail := pref.publish_source(dir, fresh, "none", config.MAX_BYTES)
	testing.expect(t, old == id && fail != "")
	data, rev, read_err := pref.read_source(dir, config.MAX_BYTES)
	testing.expect(t, read_err == "" && rev == id && string(data) == EXAMPLE)
	next: string
	next, why = pref.publish_source(dir, fresh, id, config.MAX_BYTES)
	testing.expectf(t, why == "" && next != id, "%s", why)
	q, failure := config.load(dir)
	if !testing.expectf(t, failure == "", "%s", failure) {return}
	testing.expect(t, q.settings == before && q.dir != p.dir && strings.has_prefix(q.dir, dir))
	restored: pref.Settings
	restored, why = pref.load_settings_at(p.dir, &p.settings)
	testing.expect(t, why == "" && restored.new_velocity == 50)
}
