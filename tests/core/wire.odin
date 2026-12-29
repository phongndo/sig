package core_tests

import "../../src/wire"
import "core:encoding/json"
import "core:strings"
import "core:testing"
import "core:unicode/utf8"

@(test)
preflight :: proc(t: ^testing.T) {
	for s in ([]string{`{"tick":960,"gain_db":-3.5}`, "9007199254740991", "-9007199254740991"}) {
		testing.expect(t, wire.safe(transmute([]byte)s))
	}
	for s in ([]string{"", "{}\x00{}", "18446744073709551616", "-9007199254740992"}) {
		testing.expect(t, !wire.safe(transmute([]byte)s))
	}
}

// Keep the full tokenizer as a differential oracle for the shortcuts.
@(private = "file")
reference_preflight :: proc(data: []byte) -> bool {
	if len(data) == 0 ||
	   len(data) > 16 << 20 ||
	   strings.contains(string(data), "\x00") ||
	   !utf8.valid_string(string(data)) {return false}
	t := json.make_tokenizer(string(data), .JSON, true)
	depth, containers := 0, 0
	for _ in 0 ..< 3_000_000 {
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

@(test)
preflight_tokenizer_agreement :: proc(t: ^testing.T) {
	// Exercise every byte before, inside and after ordinary fields, escapes
	// and UTF-8. Include malformed prefixes and truncated strings.
	cases := [?]string {
		`{"id":"n34","sample":"kick","tick":960,"velocity":107}`,
		`[{},[],":,[]","",9007199254740992,-0.5e2]`,
		`{"escaped":"\u1234 \\ \"","unicode":"夜🎵","valid":false}`,
		"\ufeff {\n\t\"a\":-9007199254740991,\"b\":true}",
	}
	for text in cases {
		data := make([]byte, len(text))
		defer delete(data)
		copy(data, text)
		for i in 0 ..< len(data) {
			for b in 0 ..< 256 {
				data[i] = byte(b)
				testing.expect_value(t, wire.safe(data), reference_preflight(data))
			}
			data[i] = text[i]
			testing.expect_value(t, wire.safe(data[:i]), reference_preflight(data[:i]))
		}
	}
	// A quoted field, a comma and a colon consume three distinct tokens.
	// The EOF token must itself fit the budget.
	long := strings.repeat(`"x",:`, 1_000_000)
	defer delete(long)
	for text in ([]string{long, long[:len(long) - 1]}) {
		data := transmute([]byte)text
		testing.expect_value(t, wire.safe(data), reference_preflight(data))
	}
}
