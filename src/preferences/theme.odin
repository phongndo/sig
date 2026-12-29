// Strict, bounded HTML "#RRGGBB" theme presets and user preference persistence.
//
// Ownership contract:
// - theme_path() allocates the returned path string with context.allocator
//   (caller frees with delete when non-empty).
// - theme_encode() allocates only the returned []byte with context.allocator
//   (zero allocation on error); returned error strings are static literals.
// - theme_decode() and load_theme() return value-type Theme and static error
//   strings; all internal read buffers are freed before returning.
// - save_theme() frees all internal buffers and returns a static error string.
package preferences

import "../wire"
import "core:encoding/json"
import "core:fmt"
import "core:strings"
import "core:unicode/utf8"

THEME_COUNT :: 5
THEME_VERSION :: 1
MAX_THEME_BYTES :: 16 * 1024

Theme :: struct {
	bg,
	strip,
	panel,
	rule,
	focus,
	hover,
	fg,
	dim,
	soft,
	accent,
	warn,
	ink,
	line,
	armed,
	keyline,
	disabled,
	positive,
	caution,
	playhead: u32,
	tracks,
	samples:                                                                                                                     [8]u32,
}

@(private = "file")
THEME_NAMES :: [THEME_COUNT]string{"Studio", "Graphite", "Fjord", "Violet", "Paper"}
@(private = "file")
THEME_SLUGS :: [THEME_COUNT]string{"studio", "graphite", "fjord", "violet", "paper"}

@(private = "file")
THEME_PRESETS :: [THEME_COUNT]Theme {
	// 0: Studio (current dark default from apps/desktop/paint.odin & interface.odin)
	{
		bg = 0x0a0b0c,
		strip = 0x121314,
		panel = 0x161719,
		rule = 0x292b2c,
		focus = 0x202224,
		hover = 0x343638,
		fg = 0xeeeeed,
		dim = 0xb7b9ba,
		soft = 0x8b8e92,
		accent = 0xff712e,
		warn = 0xff7663,
		ink = 0x0a0a09,
		line = 0x040506,
		armed = 0x3b2115,
		keyline = 0x414344,
		disabled = 0x52555d,
		positive = 0x75c6a0,
		caution = 0xeadd75,
		playhead = 0xff712e,
		tracks = {0xd69a74, 0x83ad9f, 0x9b99c2, 0x829fb7, 0xbaa775, 0xbe8892, 0xa3b081, 0x81aab6},
		samples = {0xe3a17d, 0xc6b080, 0x8caec4, 0xb893a1, 0x7ab0b7, 0x85b2a4, 0xa49ecf, 0x8aa8c6},
	},
	// 1: Graphite (neutral muted monochrome with restrained tungsten amber)
	{
		bg = 0x131416,
		strip = 0x1a1b1e,
		panel = 0x1f2124,
		rule = 0x33373c,
		focus = 0x282b2f,
		hover = 0x3d4248,
		fg = 0xebebea,
		dim = 0xb4b8be,
		soft = 0x868c94,
		accent = 0xd8a657,
		warn = 0xe06c65,
		ink = 0x111214,
		line = 0x0c0d0e,
		armed = 0x3a3224,
		keyline = 0x4c525a,
		disabled = 0x575d66,
		positive = 0x7db89a,
		caution = 0xdcc478,
		playhead = 0xe5b567,
		tracks = {0xb8967c, 0x7fa39a, 0x9394b0, 0x7c97ab, 0xb0a178, 0xb08690, 0x94a37d, 0x7da1ab},
		samples = {0xc7a387, 0xb8a882, 0x89a6ba, 0xb8909a, 0x80a9b0, 0x89b0a1, 0xa29fc2, 0x88a3bd},
	},
	// 2: Fjord (cool Nordic slate with crisp ice-teal focus)
	{
		bg = 0x0b1016,
		strip = 0x111820,
		panel = 0x161f29,
		rule = 0x293746,
		focus = 0x1f2b38,
		hover = 0x334456,
		fg = 0xeaf1f6,
		dim = 0xaab9c7,
		soft = 0x7c90a3,
		accent = 0x38bdf8,
		warn = 0xf47174,
		ink = 0x071014,
		line = 0x05090d,
		armed = 0x14333b,
		keyline = 0x42566b,
		disabled = 0x4e6073,
		positive = 0x5ed0a8,
		caution = 0xe8cf74,
		playhead = 0x5ce1e6,
		tracks = {0x6fb7d6, 0x6ec4b4, 0x8f9cd6, 0xd49a79, 0x9bc487, 0xc98ca8, 0xd4be77, 0x6ab4c9},
		samples = {0x7bc4e0, 0x7ad1c0, 0x9ca8e0, 0xdfa686, 0xa8cf95, 0xd49ab5, 0xdec985, 0x79c2d6},
	},
	// 3: Violet (obsidian plum with restrained lavender accent)
	{
		bg = 0x0e0c14,
		strip = 0x15121d,
		panel = 0x1b1725,
		rule = 0x312b42,
		focus = 0x252033,
		hover = 0x3d3652,
		fg = 0xf0eef6,
		dim = 0xb8b2c7,
		soft = 0x8a839c,
		accent = 0xa78bfa,
		warn = 0xf87171,
		ink = 0x0d0b12,
		line = 0x07060a,
		armed = 0x2e1f45,
		keyline = 0x4e4666,
		disabled = 0x575169,
		positive = 0x6ee7b7,
		caution = 0xf2d06b,
		playhead = 0xc4b5fd,
		tracks = {0xa88ee0, 0x7ec4b8, 0xd696b8, 0x84a8d9, 0xd4a47b, 0x99c28a, 0xc790a8, 0x7ab8cc},
		samples = {0xb89ef0, 0x8bd1c5, 0xe3a5c6, 0x92b5e6, 0xe0b289, 0xa7cf99, 0xd49eb5, 0x88c5d9},
	},
	// 4: Paper (daylight drafting surface with graphite ink and deep vermilion)
	{
		bg = 0xf5f4f0,
		strip = 0xebe9e3,
		panel = 0xffffff,
		rule = 0xcfcbc1,
		focus = 0xe2dfd7,
		hover = 0xd6d2c8,
		fg = 0x17181a,
		dim = 0x4a4d52,
		soft = 0x6c7077,
		accent = 0xd94e1f,
		warn = 0xc9352b,
		ink = 0xfaf9f6,
		line = 0xdedad0,
		armed = 0xf6dfd4,
		keyline = 0xb4afa3,
		disabled = 0x9fa3aa,
		positive = 0x1f855a,
		caution = 0xb07d12,
		playhead = 0xd94e1f,
		tracks = {0xb85c2c, 0x2b7a68, 0x5c579e, 0x2f6c94, 0x947324, 0x9c4565, 0x527d32, 0x2b7585},
		samples = {0xc46431, 0x9e7828, 0x35759e, 0xa64a6c, 0x287d8c, 0x2e856d, 0x675fa8, 0x366fa3},
	},
}

theme_default :: proc() -> Theme {
	presets := THEME_PRESETS
	return presets[0]
}

theme_preset :: proc(i: int) -> Theme {
	presets := THEME_PRESETS
	if i < 0 || i >= THEME_COUNT {return presets[0]}
	return presets[i]
}

theme_name :: proc(i: int) -> string {
	names := THEME_NAMES
	if i < 0 || i >= THEME_COUNT {return ""}
	return names[i]
}

@(private = "file")
parse_theme_base :: proc(name: string) -> (int, bool) {
	slugs := THEME_SLUGS
	for slug, i in slugs {
		if name == slug {return i, true}
	}
	return 0, false
}

@(private = "file")
valid_rgb :: proc(c: u32) -> bool {
	return c <= 0xffffff
}

@(private = "file")
valid_theme :: proc(t: ^Theme) -> bool {
	if t == nil {return false}
	scalars := [19]u32 {
		t.bg,
		t.strip,
		t.panel,
		t.rule,
		t.focus,
		t.hover,
		t.fg,
		t.dim,
		t.soft,
		t.accent,
		t.warn,
		t.ink,
		t.line,
		t.armed,
		t.keyline,
		t.disabled,
		t.positive,
		t.caution,
		t.playhead,
	}
	for c in scalars {if !valid_rgb(c) {return false}}
	for c in t.tracks {if !valid_rgb(c) {return false}}
	for c in t.samples {if !valid_rgb(c) {return false}}
	return true
}

@(private = "file")
Theme_Field :: enum u32 {
	Bg,
	Strip,
	Panel,
	Rule,
	Focus,
	Hover,
	Fg,
	Dim,
	Soft,
	Accent,
	Warn,
	Ink,
	Line,
	Armed,
	Keyline,
	Disabled,
	Positive,
	Caution,
	Playhead,
	Tracks,
	Samples,
}

@(private = "file")
FIELD_NAMES :: [Theme_Field]string {
	.Bg       = "bg",
	.Strip    = "strip",
	.Panel    = "panel",
	.Rule     = "rule",
	.Focus    = "focus",
	.Hover    = "hover",
	.Fg       = "fg",
	.Dim      = "dim",
	.Soft     = "soft",
	.Accent   = "accent",
	.Warn     = "warn",
	.Ink      = "ink",
	.Line     = "line",
	.Armed    = "armed",
	.Keyline  = "keyline",
	.Disabled = "disabled",
	.Positive = "positive",
	.Caution  = "caution",
	.Playhead = "playhead",
	.Tracks   = "tracks",
	.Samples  = "samples",
}

@(private = "file")
scalar_ptr :: proc(t: ^Theme, f: Theme_Field) -> ^u32 {
	#partial switch f {
	case .Bg:
		return &t.bg
	case .Strip:
		return &t.strip
	case .Panel:
		return &t.panel
	case .Rule:
		return &t.rule
	case .Focus:
		return &t.focus
	case .Hover:
		return &t.hover
	case .Fg:
		return &t.fg
	case .Dim:
		return &t.dim
	case .Soft:
		return &t.soft
	case .Accent:
		return &t.accent
	case .Warn:
		return &t.warn
	case .Ink:
		return &t.ink
	case .Line:
		return &t.line
	case .Armed:
		return &t.armed
	case .Keyline:
		return &t.keyline
	case .Disabled:
		return &t.disabled
	case .Positive:
		return &t.positive
	case .Caution:
		return &t.caution
	case .Playhead:
		return &t.playhead
	}
	return nil
}

@(private = "file")
best_base_preset :: proc(t: ^Theme) -> int {
	presets := THEME_PRESETS
	best_idx := 0
	best_diff := max(int)
	for i in 0 ..< THEME_COUNT {
		base := presets[i]
		diff := 0
		for f in Theme_Field.Bg ..= Theme_Field.Playhead {
			if scalar_ptr(t, f)^ != scalar_ptr(&base, f)^ {diff += 1}
		}
		if t.tracks != base.tracks {diff += 8}
		if t.samples != base.samples {diff += 8}
		if diff < best_diff {
			best_diff = diff
			best_idx = i
			if diff == 0 {break}
		}
	}
	return best_idx
}

@(private = "file")
Theme_Writer :: struct {
	buf: [2048]byte,
	len: int,
	ok:  bool,
}

@(private = "file")
tw_str :: proc(w: ^Theme_Writer, s: string) {
	if !w.ok || w.len + len(s) > len(w.buf) {w.ok = false; return}
	copy(w.buf[w.len:], s)
	w.len += len(s)
}

@(private = "file")
tw_hex :: proc(w: ^Theme_Writer, c: u32) {
	digits := "0123456789abcdef"
	tmp := [9]byte {
		'"',
		'#',
		digits[(c >> 20) & 0xf],
		digits[(c >> 16) & 0xf],
		digits[(c >> 12) & 0xf],
		digits[(c >> 8) & 0xf],
		digits[(c >> 4) & 0xf],
		digits[c & 0xf],
		'"',
	}
	tw_str(w, string(tmp[:]))
}

@(private = "file")
tw_array :: proc(w: ^Theme_Writer, name: string, arr: [8]u32) {
	tw_str(w, `,"`)
	tw_str(w, name)
	tw_str(w, `":[`)
	for c, i in arr {
		if i > 0 {tw_str(w, `,`)}
		tw_hex(w, c)
	}
	tw_str(w, `]`)
}

theme_encode :: proc(t: ^Theme) -> ([]byte, string) {
	if !valid_theme(t) {return nil, "invalid theme colors"}
	base_idx := best_base_preset(t)
	base := theme_preset(base_idx)
	slugs := THEME_SLUGS
	names := FIELD_NAMES

	w := Theme_Writer {
		ok = true,
	}
	tw_str(&w, `{"version":1,"base":"`)
	tw_str(&w, slugs[base_idx])
	tw_str(&w, `"`)
	for f in Theme_Field.Bg ..= Theme_Field.Playhead {
		val := scalar_ptr(t, f)^
		if val != scalar_ptr(&base, f)^ {
			tw_str(&w, `,"`)
			tw_str(&w, names[f])
			tw_str(&w, `":`)
			tw_hex(&w, val)
		}
	}
	if t.tracks != base.tracks {tw_array(&w, "tracks", t.tracks)}
	if t.samples != base.samples {tw_array(&w, "samples", t.samples)}
	tw_str(&w, `}`)
	if !w.ok {return nil, "encoded theme exceeds buffer limit"}

	out := make([]byte, w.len)
	copy(out, w.buf[:w.len])
	return out, ""
}

@(private = "file")
hex_digit :: proc(b: byte) -> (u32, bool) {
	switch b {
	case '0' ..= '9':
		return u32(b - '0'), true
	case 'a' ..= 'f':
		return u32(b - 'a' + 10), true
	case 'A' ..= 'F':
		return u32(b - 'A' + 10), true
	}
	return 0, false
}

@(private = "file")
parse_hex4 :: proc(s: string) -> (u32, bool) {
	if len(s) < 4 {return 0, false}
	v: u32
	for i in 0 ..< 4 {
		d, ok := hex_digit(s[i])
		if !ok {return 0, false}
		v = (v << 4) | d
	}
	return v, true
}

@(private = "file")
decode_json_str :: proc(tok: json.Token, buf: ^[64]byte) -> (string, bool) {
	if tok.kind != .String || len(tok.text) < 2 {return "", false}
	raw := tok.text[1:len(tok.text) - 1]
	if strings.index_byte(raw, '\\') < 0 {
		if len(raw) > len(buf) {return "", false}
		return raw, true
	}
	n := 0
	for i := 0; i < len(raw); {
		b := raw[i]
		if b != '\\' {
			if n >= len(buf) {return "", false}
			buf[n] = b
			n += 1
			i += 1
			continue
		}
		if i + 1 >= len(raw) {return "", false}
		esc := raw[i + 1]
		i += 2
		out: byte
		switch esc {
		case '"', '\\', '/':
			out = esc
		case 'b':
			out = '\b'
		case 'f':
			out = '\f'
		case 'n':
			out = '\n'
		case 'r':
			out = '\r'
		case 't':
			out = '\t'
		case 'u':
			cp, ok := parse_hex4(raw[i:])
			if !ok {return "", false}
			i += 4
			if cp >= 0xD800 && cp <= 0xDBFF {
				if i + 6 > len(raw) || raw[i] != '\\' || raw[i + 1] != 'u' {return "", false}
				lo, ok2 := parse_hex4(raw[i + 2:])
				if !ok2 || lo < 0xDC00 || lo > 0xDFFF {return "", false}
				i += 6
				cp = 0x10000 + ((cp - 0xD800) << 10) + (lo - 0xDC00)
			} else if cp >= 0xDC00 && cp <= 0xDFFF {
				return "", false
			}
			enc, w := utf8.encode_rune(rune(cp))
			if n + w > len(buf) {return "", false}
			copy(buf[n:], enc[:w])
			n += w
			continue
		case:
			return "", false
		}
		if n >= len(buf) {return "", false}
		buf[n] = out
		n += 1
	}
	return string(buf[:n]), true
}

@(private = "file")
parse_html_color :: proc(tok: json.Token) -> (u32, bool) {
	buf: [64]byte
	s, ok := decode_json_str(tok, &buf)
	if !ok {return 0, false}
	return parse_color(s)
}

parse_color :: proc(s: string) -> (u32, bool) {
	if len(s) != 7 || s[0] != '#' {return 0, false}
	v: u32
	for i in 1 ..< 7 {
		d, dok := hex_digit(s[i])
		if !dok {return 0, false}
		v = (v << 4) | d
	}
	return v, true
}

// The color editor and CLI enumerate the same stable field names.
SCALAR_COLORS :: int(Theme_Field.Tracks)
COLOR_COUNT :: SCALAR_COLORS + 16

color_name :: proc(i: int) -> string {
	if i < 0 || i >= COLOR_COUNT {return ""}
	if i < SCALAR_COLORS {names := FIELD_NAMES; return names[Theme_Field(i)]}
	channels := [16]string {
		"track1",
		"track2",
		"track3",
		"track4",
		"track5",
		"track6",
		"track7",
		"track8",
		"sample1",
		"sample2",
		"sample3",
		"sample4",
		"sample5",
		"sample6",
		"sample7",
		"sample8",
	}
	return channels[i - SCALAR_COLORS]
}

color_at :: proc(t: ^Theme, i: int) -> ^u32 {
	if i < 0 || i >= COLOR_COUNT || t == nil {return nil}
	if i < SCALAR_COLORS {return scalar_ptr(t, Theme_Field(i))}
	if i < SCALAR_COLORS + 8 {return &t.tracks[i - SCALAR_COLORS]}
	return &t.samples[i - SCALAR_COLORS - 8]
}

@(private = "file")
theme_next :: proc(t: ^json.Tokenizer) -> (json.Token, bool) {
	tok, err := json.get_token(t)
	if err != nil && err != .EOF {return {}, false}
	return tok, true
}

@(private = "file")
parse_color_array :: proc(t: ^json.Tokenizer) -> ([8]u32, string) {
	arr: [8]u32
	open, ok := theme_next(t)
	if !ok || open.kind != .Open_Bracket {return arr, "color palette must be an array"}
	item, ok2 := theme_next(t)
	if !ok2 || item.kind == .Close_Bracket {return arr, "color palette must have 8 entries"}
	count := 0
	for {
		if count >= 8 {return arr, "color palette must have exactly 8 entries"}
		col, cok := parse_html_color(item)
		if !cok {return arr, "invalid HTML #RRGGBB color"}
		arr[count] = col
		count += 1

		sep, ok3 := theme_next(t)
		if !ok3 {return arr, "invalid color array"}
		if sep.kind == .Close_Bracket {break}
		if sep.kind != .Comma {return arr, "expected comma or closing bracket in color array"}
		item, ok2 = theme_next(t)
		if !ok2 {return arr, "invalid color array"}
	}
	if count != 8 {return arr, "color palette must have exactly 8 entries"}
	return arr, ""
}

theme_decode :: proc(data: []byte) -> (Theme, string) {
	def := theme_default()
	if len(data) == 0 {return def, "empty theme file"}
	if len(data) > MAX_THEME_BYTES {return def, "theme file exceeds 16 KiB limit"}
	if !wire.safe(data) {return def, "invalid or unsafe JSON"}

	tk := json.make_tokenizer(string(data), .JSON, true)
	open, ok := theme_next(&tk)
	if !ok || open.kind != .Open_Brace {return def, "theme must be a JSON object"}

	tok, tok_ok := theme_next(&tk)
	if !tok_ok {return def, "invalid theme JSON"}
	if tok.kind == .Close_Brace {return def, "empty theme object"}

	has_version := false
	has_base := false
	base_idx := 0
	overrides: Theme
	seen_fields: bit_set[Theme_Field]
	names := FIELD_NAMES

	for {
		kbuf: [64]byte
		key, kok := decode_json_str(tok, &kbuf)
		if !kok {return def, "expected object key in theme"}
		colon, cok := theme_next(&tk)
		if !cok || colon.kind != .Colon {return def, "expected colon after theme key"}

		switch key {
		case "version":
			if has_version {return def, "duplicate version field"}
			has_version = true
			vtok, vok := theme_next(&tk)
			if !vok || vtok.kind != .Integer || vtok.text != "1" {
				return def, "unsupported theme version"
			}
		case "base":
			if has_base {return def, "duplicate base field"}
			has_base = true
			vtok, vok := theme_next(&tk)
			if !vok {return def, "invalid base preset"}
			vbuf: [64]byte
			bname, bok := decode_json_str(vtok, &vbuf)
			if !bok {return def, "base preset must be a string"}
			idx, iok := parse_theme_base(bname)
			if !iok {return def, "unknown base theme preset"}
			base_idx = idx
		case:
			matched := false
			field: Theme_Field
			for f in Theme_Field {
				if names[f] == key {
					matched = true
					field = f
					break
				}
			}
			if !matched {return def, "unknown field in theme"}
			if field in seen_fields {return def, "duplicate field in theme"}
			seen_fields += {field}
			if field == .Tracks {
				arr, aerr := parse_color_array(&tk)
				if aerr != "" {return def, aerr}
				overrides.tracks = arr
			} else if field == .Samples {
				arr, aerr := parse_color_array(&tk)
				if aerr != "" {return def, aerr}
				overrides.samples = arr
			} else {
				vtok, vok := theme_next(&tk)
				if !vok {return def, "invalid theme color"}
				col, cok2 := parse_html_color(vtok)
				if !cok2 {return def, "invalid HTML #RRGGBB color"}
				scalar_ptr(&overrides, field)^ = col
			}
		}

		sep, sep_ok := theme_next(&tk)
		if !sep_ok {return def, "invalid theme JSON"}
		if sep.kind == .Close_Brace {break}
		if sep.kind != .Comma {return def, "expected comma or closing brace in theme"}
		tok, tok_ok = theme_next(&tk)
		if !tok_ok {return def, "invalid theme JSON"}
	}

	if !has_version {return def, "missing version field in theme"}
	eof, eof_ok := theme_next(&tk)
	if !eof_ok || eof.kind != .EOF {return def, "trailing data after theme JSON"}

	out := theme_preset(base_idx)
	for f in Theme_Field.Bg ..= Theme_Field.Playhead {
		if f in seen_fields {scalar_ptr(&out, f)^ = scalar_ptr(&overrides, f)^}
	}
	if .Tracks in seen_fields {out.tracks = overrides.tracks}
	if .Samples in seen_fields {out.samples = overrides.samples}
	return out, ""
}

// Resolve the user config directory containing theme.json (sibling of workspaces dir).
@(private)
theme_config_dir :: proc() -> string {
	ws_dir := root()
	if ws_dir == "" {return ""}
	defer delete(ws_dir)
	when ODIN_OS == .Windows {
		suffix :: `\workspaces`
	} else {
		suffix :: "/workspaces"
	}
	if !strings.has_suffix(ws_dir, suffix) {return ""}
	parent := ws_dir[:len(ws_dir) - len(suffix)]
	if parent == "" {return ""}
	return strings.clone(parent)
}

// Return path to user theme.json (sibling of preferences.root() workspaces dir).
// Caller owns the returned non-empty string (allocated with context.allocator).
theme_path :: proc() -> string {
	dir := theme_config_dir()
	if dir == "" {return ""}
	defer delete(dir)
	return theme_file(dir)
}

theme_file :: proc(dir: string) -> string {
	if dir == "" {return ""}
	when ODIN_OS == .Windows {
		return fmt.aprintf(`%s\theme.json`, dir)
	} else {
		return fmt.aprintf("%s/theme.json", dir)
	}
}

// Load user theme.json, returning theme_default() with no error if absent.
load_theme :: proc() -> (Theme, string) {
	dir := theme_config_dir()
	if dir == "" {return theme_default(), ""}
	defer delete(dir)
	return load_theme_at(dir)
}

load_theme_at :: proc(dir: string, initial: ^Theme = nil) -> (Theme, string) {
	base := theme_default()
	if initial != nil {base = initial^}
	if dir == "" {return base, ""}
	return platform_load_theme(dir, base)
}

// Atomically save user theme.json in the user-only config directory.
save_theme :: proc(t: ^Theme) -> string {
	dir := theme_config_dir()
	defer delete(dir)
	return save_theme_at(dir, t)
}

save_theme_at :: proc(dir: string, t: ^Theme) -> string {
	if dir == "" {return "no user configuration directory available"}
	data, err := theme_encode(t)
	if err != "" {return err}
	defer delete(data)
	return platform_save_theme(dir, data)
}
