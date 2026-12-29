package main

import "core:testing"
import s "vendor:sdl3"

@(private = "file")
Key_Case :: struct {
	key:    s.Keycode,
	offset: int,
}

@(private = "file")
LOWER_KEYS :: [17]Key_Case {
	{s.K_Z, 0},
	{s.K_S, 1},
	{s.K_X, 2},
	{s.K_D, 3},
	{s.K_C, 4},
	{s.K_V, 5},
	{s.K_G, 6},
	{s.K_B, 7},
	{s.K_H, 8},
	{s.K_N, 9},
	{s.K_J, 10},
	{s.K_M, 11},
	{s.K_COMMA, 12},
	{s.K_L, 13},
	{s.K_PERIOD, 14},
	{s.K_SEMICOLON, 15},
	{s.K_SLASH, 16},
}

@(private = "file")
UPPER_KEYS :: [20]Key_Case {
	{s.K_Q, 12},
	{s.K_2, 13},
	{s.K_W, 14},
	{s.K_3, 15},
	{s.K_E, 16},
	{s.K_R, 17},
	{s.K_5, 18},
	{s.K_T, 19},
	{s.K_6, 20},
	{s.K_Y, 21},
	{s.K_7, 22},
	{s.K_U, 23},
	{s.K_I, 24},
	{s.K_9, 25},
	{s.K_O, 26},
	{s.K_0, 27},
	{s.K_P, 28},
	{s.K_LEFTBRACKET, 29},
	{s.K_EQUALS, 30},
	{s.K_RIGHTBRACKET, 31},
}

@(test)
keys_layout_octave4 :: proc(t: ^testing.T) {
	seen: [32]bool

	lower := LOWER_KEYS
	for tc in lower {
		pitch, ok := key_pitch(tc.key, KEY_OCTAVE_DEFAULT)
		testing.expectf(t, ok, "expected lower key %v to map at octave 4", tc.key)
		testing.expect_value(t, pitch, 60 + tc.offset)
		seen[tc.offset] = true
	}

	upper := UPPER_KEYS
	for tc in upper {
		pitch, ok := key_pitch(tc.key, KEY_OCTAVE_DEFAULT)
		testing.expectf(t, ok, "expected upper key %v to map at octave 4", tc.key)
		testing.expect_value(t, pitch, 60 + tc.offset)
		seen[tc.offset] = true
	}

	// All 32 chromatic semitones C4..G6 (MIDI 60..91) are covered.
	for covered, semitone in seen {
		testing.expectf(t, covered, "missing chromatic semitone offset %d", semitone)
	}

	// Lower row top (comma..slash) overlaps upper row bottom (Q..E) on C5..E5.
	overlaps := [][2]s.Keycode {
		{s.K_COMMA, s.K_Q},
		{s.K_L, s.K_2},
		{s.K_PERIOD, s.K_W},
		{s.K_SEMICOLON, s.K_3},
		{s.K_SLASH, s.K_E},
	}
	for pair, i in overlaps {
		lp, lok := key_pitch(pair[0], KEY_OCTAVE_DEFAULT)
		up, uok := key_pitch(pair[1], KEY_OCTAVE_DEFAULT)
		testing.expect(t, lok && uok, "expected overlapping pair to map")
		testing.expect_value(t, lp, 72 + i)
		testing.expect_value(t, up, lp)
	}
}

@(test)
keys_unmapped :: proc(t: ^testing.T) {
	expected: [128]bool
	lower := LOWER_KEYS
	for tc in lower {expected[int(tc.key)] = true}
	upper := UPPER_KEYS
	for tc in upper {expected[int(tc.key)] = true}

	// Exhaustively check all 7-bit ASCII keycodes (including gap keys A, F, K, ', \,
	// `, 1, 4, 8, -, space, control chars, and uppercase letters).
	mapped_count := 0
	for code in 0 ..< 128 {
		pitch, ok := key_pitch(s.Keycode(code), KEY_OCTAVE_DEFAULT)
		if expected[code] {
			testing.expectf(t, ok, "expected ASCII keycode %d to map", code)
			mapped_count += 1
		} else {
			testing.expectf(t, !ok, "unexpected mapping for ASCII keycode %d -> %d", code, pitch)
			testing.expect_value(t, pitch, 0)
		}
	}
	testing.expect_value(t, mapped_count, len(LOWER_KEYS) + len(UPPER_KEYS))

	// Explicit gap, modifier, navigation, function, numpad, and sentinel keycodes.
	rejected := []s.Keycode {
		s.K_UNKNOWN,
		s.K_A,
		s.K_F,
		s.K_K,
		s.K_APOSTROPHE,
		s.K_BACKSLASH,
		s.K_GRAVE,
		s.K_1,
		s.K_4,
		s.K_8,
		s.K_MINUS,
		s.K_SPACE,
		s.K_RETURN,
		s.K_ESCAPE,
		s.K_TAB,
		s.K_BACKSPACE,
		s.K_DELETE,
		s.K_LEFT,
		s.K_RIGHT,
		s.K_UP,
		s.K_DOWN,
		s.K_F1,
		s.K_F12,
		s.K_LSHIFT,
		s.K_LCTRL,
		s.K_LALT,
		s.K_LGUI,
		s.K_KP_0,
		s.K_KP_2,
		s.K_KP_3,
		s.K_KP_5,
		s.K_KP_6,
		s.K_KP_7,
		s.K_KP_9,
		s.K_KP_PERIOD,
		s.K_KP_DIVIDE,
		s.K_KP_EQUALS,
		s.Keycode(s.K_SCANCODE_MASK),
		max(s.Keycode),
	}
	for key in rejected {
		pitch, ok := key_pitch(key, KEY_OCTAVE_DEFAULT)
		testing.expectf(t, !ok, "expected keycode %v to be unmapped", key)
		testing.expect_value(t, pitch, 0)
	}
}

@(test)
keys_octaves_and_bounds :: proc(t: ^testing.T) {
	all: [len(LOWER_KEYS) + len(UPPER_KEYS)]Key_Case
	lower := LOWER_KEYS
	upper := UPPER_KEYS
	copy(all[:len(LOWER_KEYS)], lower[:])
	copy(all[len(LOWER_KEYS):], upper[:])

	// Octaves -1..=7: every mapped key fits inside MIDI 0..=127.
	for octave in KEY_OCTAVE_MIN ..= 7 {
		base := (octave + 1) * 12
		for tc in all {
			pitch, ok := key_pitch(tc.key, octave)
			testing.expectf(t, ok, "expected key %v at octave %d to be in range", tc.key, octave)
			testing.expect_value(t, pitch, base + tc.offset)
		}
	}

	// Exact floor (MIDI 0) and full-range ceiling (MIDI 127).
	p_min, ok_min := key_pitch(s.K_Z, KEY_OCTAVE_MIN)
	testing.expect(t, ok_min, "Z at octave -1 should map to MIDI 0")
	testing.expect_value(t, p_min, KEY_MIDI_MIN)

	p_top7, ok_top7 := key_pitch(s.K_RIGHTBRACKET, 7)
	testing.expect(t, ok_top7, "] at octave 7 should map to MIDI 127")
	testing.expect_value(t, p_top7, KEY_MIDI_MAX)

	// Octave 8: Z (108) .. T (127) are valid; 6 (128) .. ] (139) exceed MIDI 127.
	p_t8, ok_t8 := key_pitch(s.K_T, 8)
	testing.expect(t, ok_t8, "T at octave 8 should map to MIDI 127")
	testing.expect_value(t, p_t8, KEY_MIDI_MAX)

	p_68, ok_68 := key_pitch(s.K_6, 8)
	testing.expect(t, !ok_68, "6 at octave 8 would be 128 and must fail")
	testing.expect_value(t, p_68, 0)

	// Octave 9: Z (120) .. B (127) are valid; H (128) and above + all upper keys fail.
	p_z9, ok_z9 := key_pitch(s.K_Z, KEY_OCTAVE_MAX)
	testing.expect(t, ok_z9, "Z at octave 9 should map to MIDI 120")
	testing.expect_value(t, p_z9, 120)

	p_b9, ok_b9 := key_pitch(s.K_B, KEY_OCTAVE_MAX)
	testing.expect(t, ok_b9, "B at octave 9 should map to MIDI 127")
	testing.expect_value(t, p_b9, KEY_MIDI_MAX)

	p_h9, ok_h9 := key_pitch(s.K_H, KEY_OCTAVE_MAX)
	testing.expect(t, !ok_h9, "H at octave 9 would be 128 and must fail")
	testing.expect_value(t, p_h9, 0)

	p_q9, ok_q9 := key_pitch(s.K_Q, KEY_OCTAVE_MAX)
	testing.expect(t, !ok_q9, "Q at octave 9 would be 132 and must fail")
	testing.expect_value(t, p_q9, 0)

	// Out-of-range octaves (including extreme ints for overflow safety) always fail.
	bad_octaves := []int {
		min(int),
		-1000,
		-3,
		KEY_OCTAVE_MIN - 1,
		KEY_OCTAVE_MAX + 1,
		11,
		1000,
		max(int),
	}
	for octave in bad_octaves {
		for tc in all {
			pitch, ok := key_pitch(tc.key, octave)
			testing.expectf(
				t,
				!ok,
				"expected out-of-range octave %d key %v to fail",
				octave,
				tc.key,
			)
			testing.expect_value(t, pitch, 0)
		}
	}

	// Exhaustive invariant across octaves -12..=12 and reachability of MIDI 0..=127.
	reachable: [128]bool
	for octave in -12 ..= 12 {
		for tc in all {
			pitch, ok := key_pitch(tc.key, octave)
			in_octave := octave >= KEY_OCTAVE_MIN && octave <= KEY_OCTAVE_MAX
			expected_pitch := (octave + 1) * 12 + tc.offset
			should_ok :=
				in_octave && expected_pitch >= KEY_MIDI_MIN && expected_pitch <= KEY_MIDI_MAX
			testing.expect_value(t, ok, should_ok)
			if should_ok {
				testing.expect_value(t, pitch, expected_pitch)
				testing.expect(
					t,
					pitch >= KEY_MIDI_MIN && pitch <= KEY_MIDI_MAX,
					"pitch in MIDI range",
				)
				reachable[pitch] = true
			} else {
				testing.expect_value(t, pitch, 0)
			}
		}
	}
	for hit, midi in reachable {
		testing.expectf(t, hit, "MIDI pitch %d should be reachable across valid octaves", midi)
	}
}
