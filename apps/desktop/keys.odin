package main

import s "vendor:sdl3"

// Inclusive MIDI pitch and base-octave bounds for QWERTY piano auditioning.
// Base octave follows scientific MIDI pitch notation: octave 4 maps Z to C4 (60),
// octave -1 maps Z to C-1 (0), and octave 9 maps Z to C9 (120).
KEY_MIDI_MIN :: 0
KEY_MIDI_MAX :: 127
KEY_OCTAVE_MIN :: -1
KEY_OCTAVE_MAX :: 9
KEY_OCTAVE_DEFAULT :: 4

@(private = "file")
key_semitone :: proc(key: s.Keycode) -> (offset: int, ok: bool) {
	switch key {
	// Lower chromatic row: Z S X D C V G B H N J M , L . ; / (C..E+1)
	case s.K_Z:
		return 0, true
	case s.K_S:
		return 1, true
	case s.K_X:
		return 2, true
	case s.K_D:
		return 3, true
	case s.K_C:
		return 4, true
	case s.K_V:
		return 5, true
	case s.K_G:
		return 6, true
	case s.K_B:
		return 7, true
	case s.K_H:
		return 8, true
	case s.K_N:
		return 9, true
	case s.K_J:
		return 10, true
	case s.K_M:
		return 11, true
	case s.K_COMMA:
		return 12, true
	case s.K_L:
		return 13, true
	case s.K_PERIOD:
		return 14, true
	case s.K_SEMICOLON:
		return 15, true
	case s.K_SLASH:
		return 16, true

	// Upper chromatic row: Q 2 W 3 E R 5 T 6 Y 7 U I 9 O 0 P [ = ] (C+1..G+2)
	case s.K_Q:
		return 12, true
	case s.K_2:
		return 13, true
	case s.K_W:
		return 14, true
	case s.K_3:
		return 15, true
	case s.K_E:
		return 16, true
	case s.K_R:
		return 17, true
	case s.K_5:
		return 18, true
	case s.K_T:
		return 19, true
	case s.K_6:
		return 20, true
	case s.K_Y:
		return 21, true
	case s.K_7:
		return 22, true
	case s.K_U:
		return 23, true
	case s.K_I:
		return 24, true
	case s.K_9:
		return 25, true
	case s.K_O:
		return 26, true
	case s.K_0:
		return 27, true
	case s.K_P:
		return 28, true
	case s.K_LEFTBRACKET:
		return 29, true
	case s.K_EQUALS:
		return 30, true
	case s.K_RIGHTBRACKET:
		return 31, true
	}
	return 0, false
}

// Map a physical QWERTY piano key and MIDI base octave (KEY_OCTAVE_MIN..=KEY_OCTAVE_MAX)
// to a MIDI pitch in KEY_MIDI_MIN..=KEY_MIDI_MAX. Returns (0, false) for unmapped keys,
// out-of-range octaves, or pitches outside 0..=127.
key_pitch :: proc(key: s.Keycode, octave: int) -> (pitch: int, ok: bool) {
	if octave < KEY_OCTAVE_MIN || octave > KEY_OCTAVE_MAX {
		return 0, false
	}
	offset, mapped := key_semitone(key)
	if !mapped {
		return 0, false
	}
	p := (octave + 1) * 12 + offset
	if p < KEY_MIDI_MIN || p > KEY_MIDI_MAX {
		return 0, false
	}
	return p, true
}
