package workspace

import "../wire"
import "core:encoding/json"
import "core:strconv"
import "core:strings"
import "core:unicode/utf8"

PRESET_VERSION :: 1
MAX_PRESET_BYTES :: 32 * 1024
MIN_RATIO :: 1
MAX_RATIO :: RATIO_SCALE - 1

// Serialized IDs belong to the layout format. Custom display names and
// bindings are application preferences, never identifiers in this tree.
@(private = "file")
PANEL_IDS :: [Panel]string {
	.Arrangement = "arrangement",
	.Sequencer   = "sequencer",
	.Roll        = "roll",
	.Mixer       = "mixer",
	.Sounds      = "sounds",
	.Inspector   = "inspector",
	.Spectrum    = "spectrum",
	.Keyboard    = "keyboard",
	.Custom1     = "custom1",
	.Custom2     = "custom2",
	.Custom3     = "custom3",
	.Custom4     = "custom4",
	.Custom5     = "custom5",
	.Custom6     = "custom6",
	.Custom7     = "custom7",
	.Custom8     = "custom8",
}

panel_name :: proc(p: Panel) -> string {
	if int(p) < 0 || int(p) >= PANEL_COUNT {return ""}
	ids := PANEL_IDS
	return ids[p]
}

parse_panel :: proc(name: string) -> (Panel, bool) {
	ids := PANEL_IDS
	for p in Panel {if ids[p] == name {return p, true}}
	return {}, false
}

@(private = "file")
Writer :: struct {
	buf: [4096]byte,
	len: int,
	ok:  bool,
}

@(private = "file")
write_str :: proc(wr: ^Writer, s: string) {
	if !wr.ok || wr.len + len(s) > len(wr.buf) {
		wr.ok = false
		return
	}
	copy(wr.buf[wr.len:], s)
	wr.len += len(s)
}

@(private = "file")
write_byte :: proc(wr: ^Writer, b: byte) {
	if !wr.ok || wr.len >= len(wr.buf) {
		wr.ok = false
		return
	}
	wr.buf[wr.len] = b
	wr.len += 1
}

@(private = "file")
write_int :: proc(wr: ^Writer, v: int) {
	tmp: [24]byte
	write_str(wr, strconv.write_int(tmp[:], i64(v), 10))
}

@(private = "file")
encode_node :: proc(w: ^Workspace, idx: int, wr: ^Writer) -> string {
	nd := w.nodes[idx]
	switch nd.kind {
	case .Leaf:
		write_str(wr, `{"tabs":[`)
		for k in 0 ..< nd.tab_count {
			if k > 0 {write_byte(wr, ',')}
			name := panel_name(nd.tabs[k])
			if name == "" {return "invalid panel in leaf"}
			write_byte(wr, '"')
			write_str(wr, name)
			write_byte(wr, '"')
		}
		active := panel_name(nd.active)
		if active == "" {return "invalid active panel in leaf"}
		write_str(wr, `],"active":"`)
		write_str(wr, active)
		write_str(wr, `"}`)
		return ""
	case .Split:
		if nd.ratio < MIN_RATIO || nd.ratio > MAX_RATIO {
			return "split ratio must be 1..9999"
		}
		axis := "horizontal" if nd.axis == .Horizontal else "vertical"
		write_str(wr, `{"axis":"`)
		write_str(wr, axis)
		write_str(wr, `","ratio":`)
		write_int(wr, nd.ratio)
		write_str(wr, `,"first":`)
		if err := encode_node(w, nd.first, wr); err != "" {return err}
		write_str(wr, `,"second":`)
		if err := encode_node(w, nd.second, wr); err != "" {return err}
		write_byte(wr, '}')
		return ""
	case .Empty:
		return "invalid empty layout node"
	}
	return "invalid layout node"
}

encode :: proc(w: ^Workspace) -> ([]byte, string) {
	if !valid(w) {return nil, "invalid workspace"}
	wr := Writer {
		ok = true,
	}
	write_str(&wr, `{"version":1,"layout":`)
	if err := encode_node(w, w.root, &wr); err != "" {return nil, err}
	write_byte(&wr, '}')
	if !wr.ok {return nil, "encoded workspace exceeds buffer limit"}
	out := make([]byte, wr.len)
	copy(out, wr.buf[:wr.len])
	return out, ""
}

@(private = "file")
Parser :: struct {
	t:          json.Tokenizer,
	w:          Workspace,
	node_count: int,
	seen:       [PANEL_COUNT]bool,
}

@(private = "file")
next_tok :: proc(p: ^Parser) -> (json.Token, bool) {
	tok, err := json.get_token(&p.t)
	if err != nil && err != .EOF {return {}, false}
	return tok, true
}

@(private = "file")
hex_val :: proc(b: byte) -> (u32, bool) {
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
		d, ok := hex_val(s[i])
		if !ok {return 0, false}
		v = (v << 4) | d
	}
	return v, true
}

// Decode a short JSON string token into a caller-owned stack buffer without allocation.
@(private = "file")
decode_string :: proc(tok: json.Token, buf: ^[64]byte) -> (string, bool) {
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
parse_positive_int :: proc(tok: json.Token) -> (int, bool) {
	if tok.kind != .Integer || len(tok.text) == 0 || len(tok.text) > 9 {return 0, false}
	v := 0
	for i in 0 ..< len(tok.text) {
		c := tok.text[i]
		if c < '0' || c > '9' {return 0, false}
		v = v * 10 + int(c - '0')
	}
	return v, true
}

@(private = "file")
parse_tabs :: proc(p: ^Parser, nd: ^Node) -> string {
	tok, ok := next_tok(p)
	if !ok || tok.kind != .Open_Bracket {return "tabs must be an array"}
	item, ok2 := next_tok(p)
	if !ok2 {return "invalid tabs array"}
	if item.kind == .Close_Bracket {return "leaf tabs must not be empty"}
	for {
		buf: [64]byte
		name, sok := decode_string(item, &buf)
		if !sok {return "tab entry must be a panel name string"}
		panel, pok := parse_panel(name)
		if !pok {return "unknown panel name"}
		if p.seen[int(panel)] {return "duplicate panel in workspace"}
		if nd.tab_count >= PANEL_COUNT {return "too many tabs in leaf"}
		p.seen[int(panel)] = true
		nd.tabs[nd.tab_count] = panel
		nd.tab_count += 1

		sep, ok3 := next_tok(p)
		if !ok3 {return "invalid tabs array"}
		if sep.kind == .Close_Bracket {return ""}
		if sep.kind != .Comma {return "expected comma or closing bracket in tabs"}
		item, ok2 = next_tok(p)
		if !ok2 {return "invalid tabs array"}
	}
}

@(private = "file")
parse_node :: proc(p: ^Parser, depth: int) -> (int, string) {
	if depth >= MAX_NODES {return NONE, "layout nesting too deep"}
	if p.node_count >= MAX_NODES {return NONE, "too many layout nodes"}

	open, ok := next_tok(p)
	if !ok || open.kind != .Open_Brace {return NONE, "layout node must be an object"}

	idx := p.node_count
	p.node_count += 1

	SPLIT_AXIS :: u8(1 << 0)
	SPLIT_RATIO :: u8(1 << 1)
	SPLIT_FIRST :: u8(1 << 2)
	SPLIT_SECOND :: u8(1 << 3)
	LEAF_TABS :: u8(1 << 4)
	LEAF_ACTIVE :: u8(1 << 5)
	SPLIT_ALL :: SPLIT_AXIS | SPLIT_RATIO | SPLIT_FIRST | SPLIT_SECOND
	LEAF_ALL :: LEAF_TABS | LEAF_ACTIVE

	seen: u8
	nd: Node

	tok, tok_ok := next_tok(p)
	if !tok_ok {return NONE, "invalid layout node"}
	if tok.kind == .Close_Brace {return NONE, "empty layout node"}

	for {
		kbuf: [64]byte
		key, kok := decode_string(tok, &kbuf)
		if !kok {return NONE, "expected object key in layout node"}
		colon, cok := next_tok(p)
		if !cok || colon.kind != .Colon {return NONE, "expected colon after key in layout node"}

		bit: u8
		switch key {
		case "axis":
			bit = SPLIT_AXIS
		case "ratio":
			bit = SPLIT_RATIO
		case "first":
			bit = SPLIT_FIRST
		case "second":
			bit = SPLIT_SECOND
		case "tabs":
			bit = LEAF_TABS
		case "active":
			bit = LEAF_ACTIVE
		case:
			return NONE, "unknown field in layout node"
		}
		if seen & bit != 0 {return NONE, "duplicate field in layout node"}
		seen |= bit
		if (seen & SPLIT_ALL) != 0 && (seen & LEAF_ALL) != 0 {
			return NONE, "mixed split and leaf fields in layout node"
		}

		switch bit {
		case SPLIT_AXIS:
			vtok, vok := next_tok(p)
			if !vok {return NONE, "invalid split axis"}
			vbuf: [64]byte
			axis, aok := decode_string(vtok, &vbuf)
			if !aok {return NONE, "split axis must be a string"}
			if axis == "horizontal" {
				nd.axis = .Horizontal
			} else if axis == "vertical" {
				nd.axis = .Vertical
			} else {
				return NONE, "invalid split axis"
			}
		case SPLIT_RATIO:
			vtok, vok := next_tok(p)
			if !vok {return NONE, "invalid split ratio"}
			r, rok := parse_positive_int(vtok)
			if !rok || r < MIN_RATIO || r > MAX_RATIO {return NONE, "split ratio must be 1..9999"}
			nd.ratio = r
		case SPLIT_FIRST:
			child, err := parse_node(p, depth + 1)
			if err != "" {return NONE, err}
			nd.first = child
		case SPLIT_SECOND:
			child, err := parse_node(p, depth + 1)
			if err != "" {return NONE, err}
			nd.second = child
		case LEAF_TABS:
			if err := parse_tabs(p, &nd); err != "" {return NONE, err}
		case LEAF_ACTIVE:
			vtok, vok := next_tok(p)
			if !vok {return NONE, "invalid active panel"}
			vbuf: [64]byte
			name, sok := decode_string(vtok, &vbuf)
			if !sok {return NONE, "active panel must be a string"}
			panel, pok := parse_panel(name)
			if !pok {return NONE, "unknown active panel"}
			nd.active = panel
		}

		sep, sep_ok := next_tok(p)
		if !sep_ok {return NONE, "invalid layout node"}
		if sep.kind == .Close_Brace {break}
		if sep.kind != .Comma {return NONE, "expected comma or closing brace in layout node"}
		tok, tok_ok = next_tok(p)
		if !tok_ok {return NONE, "invalid layout node"}
	}

	if (seen & SPLIT_ALL) != 0 {
		if seen != SPLIT_ALL {return NONE, "missing required field in split node"}
		nd.kind = .Split
	} else {
		if seen != LEAF_ALL {return NONE, "missing required field in leaf node"}
		found := false
		for k in 0 ..< nd.tab_count {
			if nd.tabs[k] == nd.active {found = true; break}
		}
		if !found {return NONE, "active panel not present in leaf tabs"}
		nd.kind = .Leaf
	}

	p.w.nodes[idx] = nd
	return idx, ""
}

@(private = "file")
copy_canonical :: proc(src: ^Workspace, idx: int, dst: ^Workspace, next_idx: ^int) -> int {
	out_idx := next_idx^
	next_idx^ += 1
	nd := src.nodes[idx]
	if nd.kind == .Split {
		nd.first = copy_canonical(src, nd.first, dst, next_idx)
		nd.second = copy_canonical(src, nd.second, dst, next_idx)
	}
	dst.nodes[out_idx] = nd
	return out_idx
}

decode :: proc(data: []byte) -> (Workspace, string) {
	empty := Workspace {
		root = NONE,
	}
	if len(data) == 0 {return empty, "empty workspace preset"}
	if len(data) > MAX_PRESET_BYTES {return empty, "workspace preset exceeds 32 KiB limit"}
	if !wire.safe(data) {return empty, "invalid or unsafe JSON"}

	p := Parser {
		t = json.make_tokenizer(string(data), .JSON, true),
		w = empty,
	}

	open, ok := next_tok(&p)
	if !ok || open.kind != .Open_Brace {return empty, "workspace preset must be a JSON object"}

	ROOT_VERSION :: u8(1 << 0)
	ROOT_LAYOUT :: u8(1 << 1)
	ROOT_ALL :: ROOT_VERSION | ROOT_LAYOUT

	seen: u8
	root_idx := NONE

	tok, tok_ok := next_tok(&p)
	if !tok_ok {return empty, "invalid workspace JSON"}
	if tok.kind == .Close_Brace {return empty, "empty workspace preset object"}

	for {
		kbuf: [64]byte
		key, kok := decode_string(tok, &kbuf)
		if !kok {return empty, "expected object key in root"}
		colon, cok := next_tok(&p)
		if !cok || colon.kind != .Colon {return empty, "expected colon after root key"}

		switch key {
		case "version":
			if seen & ROOT_VERSION != 0 {return empty, "duplicate version field"}
			seen |= ROOT_VERSION
			vtok, vok := next_tok(&p)
			if !vok {return empty, "invalid version field"}
			ver, pok := parse_positive_int(vtok)
			if !pok || ver != PRESET_VERSION {return empty, "unsupported workspace preset version"}
		case "layout":
			if seen & ROOT_LAYOUT != 0 {return empty, "duplicate layout field"}
			seen |= ROOT_LAYOUT
			idx, err := parse_node(&p, 0)
			if err != "" {return empty, err}
			root_idx = idx
		case:
			return empty, "unknown field in workspace preset"
		}

		sep, sep_ok := next_tok(&p)
		if !sep_ok {return empty, "invalid workspace JSON"}
		if sep.kind == .Close_Brace {break}
		if sep.kind != .Comma {return empty, "expected comma or closing brace in root"}
		tok, tok_ok = next_tok(&p)
		if !tok_ok {return empty, "invalid workspace JSON"}
	}

	if seen != ROOT_ALL {return empty, "missing required root field"}
	eof, eof_ok := next_tok(&p)
	if !eof_ok || eof.kind != .EOF {return empty, "trailing data after workspace JSON"}

	p.w.root = root_idx
	if !valid(&p.w) {return empty, "invalid workspace layout"}

	canonical := Workspace {
		root = 0,
	}
	next_idx := 0
	canonical.root = copy_canonical(&p.w, p.w.root, &canonical, &next_idx)
	if !valid(&canonical) {return empty, "invalid workspace layout"}
	return canonical, ""
}
