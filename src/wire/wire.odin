package wire

import "core:encoding/json"
import "core:strings"
import "core:unicode/utf8"

// Resource and numerical preflight. Follow with strict JSON parse or unmarshal.
// Limit object/array count separately from depth to bound allocation amplification.
MAX_INT :: 9_007_199_254_740_991
safe :: proc(data: []byte) -> bool {
	if len(data) == 0 ||
	   len(data) > 16 << 20 ||
	   strings.contains(string(data), "\x00") ||
	   !utf8.valid_string(string(data)) {return false}
	t := json.make_tokenizer(string(data), .JSON, true)
	depth, containers := 0, 0
	scan: for _ in 0 ..< 3_000_000 {
		// Punctuation and plain quoted fields dominate dense manifests.
		// Consume exactly one token per iteration. Both quotes are ASCII
		// with width one, and the skipped run contains no line breaks.
		switch t.r {
		case ',', ':':
			json.next_rune(&t)
			continue
		case '"':
			for i := t.offset + 1; i < len(data); i += 1 {
				c := data[i]
				if c == '"' {
					t.offset = i
					json.next_rune(&t)
					continue scan
				}
				// Delegate the whole string on controls, escapes or UTF-8.
				if c < ' ' || c == '\\' || c >= utf8.RUNE_SELF {break}
			}
		}
		tok, err := json.get_token(&t)
		if tok.kind == .EOF {return depth == 0 && (err == nil || err == .EOF)}
		if err != nil {return false}
		#partial switch tok.kind {
		case .Open_Brace, .Open_Bracket:
			depth += 1
			containers += 1
			if depth > 32 || containers > 140_000 {return false}
		case .Close_Brace, .Close_Bracket:
			depth -= 1
			if depth < 0 {return false}
		case .Integer:
			digits := strings.trim_prefix(tok.text, "-")
			if len(digits) > 16 || len(digits) == 16 && digits > "9007199254740991" {return false}
		case .Float:
			if len(tok.text) > 48 {return false}
		}
	}
	return false
}
