package blocks

import pref "../preferences"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

SOURCE_NAMES :: [Source]string {
	.Position  = "position",
	.Time      = "time",
	.Tempo     = "tempo",
	.Project   = "project",
	.Track     = "track",
	.Pattern   = "pattern",
	.Sample    = "sample",
	.Notes     = "notes",
	.Clips     = "clips",
	.Revision  = "revision",
	.TrackGain = "track.gain",
	.TrackPan  = "track.pan",
	.Master    = "master",
}
KIND_NAMES :: [Kind]string {
	.Row     = "row",
	.Column  = "column",
	.Heading = "heading",
	.Label   = "label",
	.Divider = "divider",
	.Space   = "space",
	.Button  = "button",
	.Readout = "readout",
	.Meter   = "meter",
	.Control = "control",
}
TONE_NAMES :: [Tone]string {
	.Normal = "normal",
	.Muted  = "muted",
	.Accent = "accent",
}
MAX_TEXT :: 128

@(private)
valid_text :: proc(text: string) -> bool {
	if len(text) == 0 || len(text) > MAX_TEXT || !utf8.valid_string(text) {return false}
	for r in text {
		if r < 32 || r >= 127 && r <= 159 || r == '\u2028' || r == '\u2029' {return false}
	}
	return strings.trim_space(text) != ""
}

@(private)
allowed :: proc(field: string, owner: Maybe(Kind)) -> bool {
	k, block := owner.?
	if !block {return field == "title" || field == "body" || field == "padding"}
	switch field {
	case "kind", "weight":
		return true
	case "text", "tone":
		return k != .Row && k != .Column && k != .Space && k != .Divider
	case "gap", "children":
		return k == .Row || k == .Column
	case "height":
		return k != .Row && k != .Column
	case "command":
		return k == .Button
	case "source":
		return k == .Readout || k == .Meter || k == .Control
	}
	return false
}

// Maps have no stable traversal order. Report the lexicographically first
// unsupported field, without echoing arbitrary untrusted control bytes.
@(private)
fields :: proc(obj: json.Object, path: string, owner: Maybe(Kind) = nil) -> string {
	key := ""
	bad := false
	for field in obj {
		if !allowed(field, owner) && (!bad || field < key) {key, bad = field, true}
	}
	if !bad {return ""}
	if !valid_text(key) {return fmt.aprintf("%s contains an invalid field name", path)}
	return fmt.aprintf("%s.%s is not supported here", path, key)
}

@(private)
number :: proc(obj: json.Object, path, field: string, fallback, low, high: int) -> (int, string) {
	raw, supplied := obj[field]
	if !supplied {return fallback, ""}
	n, ok := raw.(i64)
	if !ok || n < i64(low) || n > i64(high) {
		return 0, fmt.aprintf("%s.%s must be an integer from %d to %d", path, field, low, high)
	}
	return int(n), ""
}

@(private)
binding :: proc(k: Kind, raw: json.Value, path: string) -> (Source, string) {
	name, _ := raw.(string)
	for tag, src in SOURCE_NAMES {
		if name != tag {continue}
		if k == .Readout && src != .Master ||
		   k == .Meter && (src == .Track || src == .Master) ||
		   k == .Control && (src == .Tempo || src == .TrackGain || src == .TrackPan) {
			return src, ""
		}
	}
	if k == .Meter {return {}, fmt.aprintf("%s.source must be master or track", path)}
	if k ==
	   .Control {return {}, fmt.aprintf("%s.source must be tempo, track.gain or track.pan", path)}
	return {}, fmt.aprintf("%s.source must name a readout", path)
}

@(private)
decode_block :: proc(
	value: json.Value,
	path: string,
	depth: int,
	remaining: ^int,
) -> (
	Block,
	string,
) {
	obj, table := value.(json.Object)
	if !table {return {}, fmt.aprintf("%s must be a block table", path)}
	name, _ := obj["kind"].(string)
	b: Block
	found := false
	for tag, k in KIND_NAMES {
		if name == tag {b.kind, found = k, true; break}
	}
	if !found {return {}, fmt.aprintf("%s.kind must name a block type", path)}
	why := fields(obj, path, b.kind)
	if why != "" {return {}, why}
	b.weight, why = number(obj, path, "weight", 1, 1, 12)
	if why != "" {return {}, why}
	if b.kind == .Row || b.kind == .Column {
		b.gap, why = number(obj, path, "gap", 4, 0, 24)
		if why != "" {return {}, why}
		children, _ := obj["children"].(json.Array)
		if len(children) < 1 || len(children) > MAX_NODES {
			return {}, fmt.aprintf("%s.children must be an array of 1 to %d blocks", path, MAX_NODES)
		}
		if depth >=
		   MAX_DEPTH {return {}, fmt.aprintf("%s.children exceeds the depth limit of %d", path, MAX_DEPTH)}
		// Reserve siblings before descending. The root also counts.
		if len(children) >
		   remaining^ {return {}, fmt.aprintf("%s.children exceeds the panel limit of %d blocks", path, MAX_NODES)}
		remaining^ -= len(children)
		b.children = make([]Block, len(children))
		for child, i in children {
			child_path := fmt.tprintf("%s.children[%d]", path, i + 1)
			b.children[i], why = decode_block(child, child_path, depth + 1, remaining)
			if why != "" {return {}, why}
		}
		return b, ""
	}
	minimum := 1 if b.kind == .Space || b.kind == .Divider else 16
	b.height, why = number(obj, path, "height", 0, minimum, 128)
	if why != "" {return {}, why}
	if "text" in obj || b.kind == .Heading || b.kind == .Label {
		text, _ := obj["text"].(string)
		if !valid_text(
			text,
		) {return {}, fmt.aprintf("%s.text must be nonblank single-line UTF-8 of at most %d bytes", path, MAX_TEXT)}
		b.text = strings.clone(text)
	}
	if raw, supplied := obj["tone"]; supplied {
		tone, _ := raw.(string)
		found = false
		for tag, t in TONE_NAMES {
			if tone == tag {b.tone, found = t, true; break}
		}
		if !found {return {}, fmt.aprintf("%s.tone must be normal, muted or accent", path)}
	}
	if b.kind == .Button {
		command, _ := obj["command"].(string)
		b.command, found = pref.key_find(command)
		if !found {return {}, fmt.aprintf("%s.command must name an editor command", path)}
	}
	if b.kind == .Control || b.kind == .Readout || b.kind == .Meter {
		b.source, why = binding(b.kind, obj["source"], path)
		if why != "" {return {}, why}
	}
	return b, ""
}

// The config loader validates the ID. All result strings and child slices
// belong to its generation arena and survive disposal of the input table.
decode :: proc(id: string, value: json.Value) -> (Panel, string) {
	path := fmt.tprintf("panels.%s", id)
	obj, table := value.(json.Object)
	if !table {return {}, fmt.aprintf("%s must be a panel table", path)}
	if why := fields(obj, path); why != "" {return {}, why}
	title, _ := obj["title"].(string)
	if !valid_text(
		title,
	) {return {}, fmt.aprintf("%s.title must be nonblank single-line UTF-8 of at most %d bytes", path, MAX_TEXT)}
	padding, why := number(obj, path, "padding", 10, 0, 32)
	if why != "" {return {}, why}
	remaining := MAX_NODES - 1
	root, err := decode_block(obj["body"], fmt.tprintf("%s.body", path), 1, &remaining)
	if err != "" {return {}, err}
	return {strings.clone(id), strings.clone(title), padding, root}, ""
}
