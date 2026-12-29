#+feature dynamic-literals
package blocks_test

import "../../src/blocks"
import pref "../../src/preferences"
import "core:encoding/json"
import vm "core:mem/virtual"
import "core:strings"
import "core:testing"

panel :: proc(body: json.Value) -> json.Object {
	return {"title" = "Tools", "body" = body}
}

parse :: proc(t: ^testing.T, raw: string) -> json.Value {
	v, err := json.parse(transmute([]byte)raw, .JSON, true)
	testing.expect(t, err == nil)
	return v
}

@(test)
nested :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	tbl := parse(
		t,
		`{
		"title":"Control room",
		"body":{"kind":"column","children":[
			{"kind":"heading","text":"Transport","tone":"accent"},
			{"kind":"row","gap":0,"children":[
				{"kind":"button","command":"transport.play","weight":12,"text":"Go"},
				{"kind":"readout","source":"position","tone":"muted","height":16}
			]},
			{"kind":"label","text":"Track"},
			{"kind":"space","height":1},
			{"kind":"divider","height":128},
			{"kind":"control","source":"track.pan"},
			{"kind":"meter","source":"master"}
		]}
	}`,
	)
	p, why := blocks.decode("desk", tbl)
	if !testing.expect(t, why == "" && len(p.root.children) == 7, why) {return}
	testing.expect(t, p.id == "desk" && p.title == "Control room" && p.padding == 10)
	testing.expect(t, p.root.kind == .Column && p.root.gap == 4 && p.root.weight == 1)
	kids := p.root.children
	testing.expect(t, kids[0].tone == .Accent && kids[0].height == 0)
	testing.expect(t, kids[1].kind == .Row && kids[1].gap == 0)
	button, value := kids[1].children[0], kids[1].children[1]
	testing.expect(
		t,
		button.command == .TransportPlay && button.text == "Go" && button.weight == 12,
	)
	testing.expect(t, value.source == .Position && value.tone == .Muted && value.height == 16)
	testing.expect(t, kids[3].height == 1 && kids[4].height == 128)
	testing.expect(t, kids[5].source == .TrackPan && kids[6].source == .Master)
	// The compiled panel retains no pointers into the input table.
	id, title, text := strings.clone("desk"), strings.clone("工具"), strings.clone("Meter")
	copy_test, err := blocks.decode(
		id,
		json.Object{"title" = title, "body" = json.Object{"kind" = "label", "text" = text}},
	)
	for input in ([]string{id, title, text}) {for &byte_ in transmute([]byte)input {byte_ = '!'}}
	testing.expect(
		t,
		err == "" &&
		copy_test.id == "desk" &&
		copy_test.title == "工具" &&
		copy_test.root.text == "Meter",
	)
}

@(test)
bindings :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	for name, source in blocks.SOURCE_NAMES {
		for kind in ([]string{"readout", "meter", "control"}) {
			body := json.Object {
				"kind"   = kind,
				"source" = name,
			}
			p, why := blocks.decode("p", panel(body))
			ok :=
				kind == "readout" && name != "master" ||
				kind == "meter" && (name == "track" || name == "master") ||
				kind == "control" &&
					(name == "track.gain" || name == "track.pan" || name == "tempo")
			if ok {
				testing.expect(t, why == "" && p.root.source == source, why)
			} else {testing.expect(t, strings.contains(why, "panels.p.body.source"), name)}
		}
	}
	for cmd in pref.Key_Command {
		body := json.Object {
			"kind"    = "button",
			"command" = pref.key_info(cmd).id,
		}
		p, why := blocks.decode("p", panel(body))
		testing.expect(t, why == "" && p.root.command == cmd, why)
	}
}

@(test)
validation :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	invalid := [?]struct {
		raw, field: string,
	} {
		{`false`, ""},
		{`{}`, ".title"},
		{`{"title":""}`, ".title"},
		{`{"title":"ok","padding":-1}`, ".padding"},
		{`{"title":"ok","padding":33}`, ".padding"},
		{`{"title":"ok","body":false}`, ".body"},
		{`{"title":"ok","body":{"kind":"button"}}`, ".body.command"},
		{`{"title":"ok","body":{"kind":"unknown"}}`, ".body.kind"},
		{`{"title":"ok","body":{"kind":"row","children":[]}}`, ".body.children"},
		{`{"title":"ok","body":{"kind":"row","children":{}}}`, ".body.children"},
		{`{"title":"ok","body":{"kind":"column","gap":25}}`, ".body.gap"},
		{`{"title":"ok","body":{"kind":"row","height":21}}`, ".body.height"},
		{`{"title":"ok","body":{"kind":"label"}}`, ".body.text"},
		{`{"title":"ok","body":{"kind":"heading","text":" "}}`, ".body.text"},
		{`{"title":"ok","body":{"kind":"button","command":"not.a.command"}}`, ".body.command"},
		{
			`{"title":"ok","body":{"kind":"control","source":"track.gain","tone":false}}`,
			".body.tone",
		},
		{`{"title":"ok","body":{"kind":"space","height":0}}`, ".body.height"},
		{`{"title":"ok","body":{"kind":"meter","source":"track","height":15}}`, ".body.height"},
		{`{"title":"ok","body":{"kind":"label","text":"x","height":129}}`, ".body.height"},
		{`{"title":"ok","body":{"kind":"space","weight":0}}`, ".body.weight"},
		{`{"title":"ok","body":{"kind":"space","weight":13}}`, ".body.weight"},
		{`{"title":"ok","body":{"kind":"space","weight":1.5}}`, ".body.weight"},
	}
	for sample in invalid {
		p, why := blocks.decode("p", parse(t, sample.raw))
		prefix := strings.concatenate({"panels.p", sample.field, " "})
		testing.expectf(
			t,
			strings.has_prefix(why, prefix) && p.id == "" && len(p.root.children) == 0,
			"%s gave %s",
			sample.raw,
			why,
		)
	}
	for sample in ([]string{"", "\n", "a\tb", "\x7f", "x\u0085", "\u2028", "\xff", strings.repeat("x", 129)}) {
		_, why := blocks.decode("p", panel(json.Object{"kind" = "label", "text" = sample}))
		testing.expect(t, strings.contains(why, "panels.p.body.text"))
	}
	bad := parse(
		t,
		`{"kind":"row","children":[{"kind":"space"},{"kind":"column","children":[{"kind":"control","source":"track.pan","z":1,"gap":0,"command":"transport.play"}]}]}`,
	)
	_, err := blocks.decode("desk", panel(bad))
	testing.expect(
		t,
		strings.contains(err, "panels.desk.body.children[2].children[1].command"),
		err,
	)
	for field in ([]string{"gap", "text", "tone", "command", "children", "source"}) {
		_, why := blocks.decode("p", panel(json.Object{"kind" = "divider", field = true}))
		testing.expect(t, strings.contains(why, field), why)
	}
	for field in ([]string{"unknown", "weight", "source"}) {
		obj := panel(json.Object{"kind" = "space"})
		obj[field] = true
		_, why := blocks.decode("p", obj)
		testing.expect(t, strings.contains(why, field), why)
	}
}

@(test)
limits :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	leaf := json.Object {
		"kind" = "space",
	}
	for count in blocks.MAX_NODES - 1 ..= blocks.MAX_NODES + 1 {
		children := make(json.Array, count)
		for &child in children {child = leaf}
		body := json.Object {
			"kind"     = "row",
			"gap"      = i64(24),
			"children" = children,
		}
		obj := panel(body)
		obj["padding"] = i64(32)
		_, why := blocks.decode("p", obj)
		testing.expect(t, (why == "") == (count < blocks.MAX_NODES), why)
	}
	body := leaf
	for depth in 2 ..= blocks.MAX_DEPTH + 1 {
		children := make(json.Array, 1)
		children[0] = body
		body = json.Object {
			"kind"     = "column",
			"children" = children,
		}
		_, why := blocks.decode("p", panel(body))
		testing.expect(t, (why == "") == (depth <= blocks.MAX_DEPTH), why)
	}
}
