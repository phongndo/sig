// Sugar Voltage. A 24-bar original house / hyperpop session. No rendered
// backing track: all the hits, harmonies, pitch cuts and echoes are notes.
package api

import "../audio"
import "../model"
import "../session"
import "core:fmt"

@(private = "file")
Sugar_Part :: struct {
	id, title, track: string,
	bars:             int,
	starts:           []int,
}

@(private = "file")
sugar_part :: proc(list: ^[dynamic]session.Command, part: Sugar_Part) {
	append(list, session.Pattern_Create{part.id, part.title, part.bars})
	for bar in part.starts {
		append(
			list,
			session.Clip_Insert {
				fmt.aprintf("%s-%d", part.id, bar),
				part.track,
				part.id,
				bar * model.BAR,
				nil,
			},
		)
	}
}

@(private = "file")
sugar_note :: proc(
	list: ^[dynamic]session.Command,
	pattern, sample: string,
	step, key, velocity: int,
	gate := 0,
	late := 0,
) {
	length: Maybe(int)
	if gate > 0 {length = gate}
	append(
		list,
		session.Note_Insert {
			pattern,
			fmt.aprintf("v%d", len(list)),
			sample,
			step * (model.BAR / 16) + late,
			key,
			velocity,
			length,
		},
	)
}

sugar :: proc(root, name, origin: string) -> string {
	sounds := [12][2]string {
		{"drive", "Pressure Kick"},
		{"snap", "Stereo Clap"},
		{"chrome", "Chrome Open"},
		{"chip", "Pin Hat"},
		{"rim", "Wire Rim"},
		{"round", "Bounce Bass"},
		{"prism", "Prism Saw"},
		{"vowel", "Sugar Vox"},
		{"crystal", "Glass Drop"},
		{"laser", "Laser"},
		{"lift", "Upsweep"},
		{"spray", "White Flash"},
	}
	s := session.create(name)
	list: [dynamic]session.Command
	edits := &list
	for sound in sounds {append(edits, session.Import{sound.x, sound.y})}
	append(edits, session.Tempo{audio.SUGAR_BPM * 1000})
	tracks := [?]struct {
		id, name:   string,
		level, pan: f64,
	} {
		{"pulse", "Kick & clap", -5.4, 0},
		{"hats", "Top line", -13.6, .05},
		{"bass", "Rubber bass", -8.8, 0},
		{"chords", "Wide stabs", -15.4, -.08},
		{"vocal", "Vox cuts", -11.8, .04},
		{"high", "Crystals", -15.6, .22},
		{"fx", "Sweeps", -14.7, -.10},
		{"space", "Air return", -1, 0},
	}
	for t in tracks {
		append(edits, session.Track_Create{t.id, t.name}, session.Mixer_Set{t.id, t.level, t.pan})
	}
	// Bus sends are independent from dry levels. The delay taps in the melody
	// stay on the grid and can be rephrased or deleted as normal notes.
	append(
		edits,
		session.Mixer_Send{"vocal", "space", -11},
		session.Mixer_Send{"high", "space", -9.5},
		session.Mixer_Send{"chords", "space", -16},
		session.Mixer_Send{"pulse", "space", -27},
		session.Effect_Insert{"plate", "space", "convolver", ":plate"},
		session.Parameter_Set{"plate", "wet", 1},
		session.Parameter_Set{"plate", "pre_delay_ms", 21},
		session.Effect_Insert{"snapper", "pulse", "compressor", ""},
		session.Parameter_Set{"snapper", "threshold_db", -10},
		session.Parameter_Set{"snapper", "ratio", 2},
		session.Parameter_Set{"snapper", "attack_ms", 17},
		session.Parameter_Set{"snapper", "release_ms", 83},
		session.Parameter_Set{"snapper", "makeup_db", 1.3},
		session.Effect_Insert{"guard", "", "limiter", ""},
		session.Parameter_Set{"guard", "drive_db", 3.8},
		session.Parameter_Set{"guard", "ceiling_db", -1.15},
		session.Parameter_Set{"guard", "release_ms", 69},
		session.Parameter_Set{"guard", "true_peak", 1},
	)
	parts := [?]Sugar_Part {
		{"floor", "Four on floor", "pulse", 2, {0, 2, 4, 16, 18, 20}},
		{"flip", "Cutaway", "pulse", 2, {6, 22}},
		{"half", "Halftime", "pulse", 2, {8, 10}},
		{"climb", "Build", "pulse", 4, {12}},
		{"shuffle", "Swing", "hats", 2, {0, 2, 4, 6, 12, 16, 18, 20, 22}},
		{"rush", "Rush", "hats", 2, {14}},
		{"spring", "Spring", "bass", 4, {0, 4, 16}},
		{"resolve", "Octaves", "bass", 4, {20}},
		{"low", "Sustain", "bass", 4, {8, 12}},
		{"beam", "Prism", "chords", 4, {0, 4, 16, 20}},
		{"cloud", "Open voicings", "chords", 4, {8, 12}},
		{"hook", "Sugar", "vocal", 4, {0, 16}},
		{"answer", "Answer", "vocal", 4, {4}},
		{"bit", "Bitcrush", "vocal", 4, {20}},
		{"cuts", "Chop up", "vocal", 2, {14}},
		{"bells", "Glass rain", "high", 4, {4, 8, 12, 16, 20}},
		{"glint", "Glint", "high", 2, {2}},
		{"flash", "Flash", "fx", 1, {0, 8, 16}},
		{"rise", "Lift", "fx", 1, {7, 15, 23}},
	}
	for part in parts {sugar_part(edits, part)}
	for loop in ([]string{"floor", "flip", "half", "climb"}) {
		bars := 4 if loop == "climb" else 2
		for bar in 0 ..< bars {
			for beat in 0 ..< 4 {
				k := bar * 16 + beat * 4
				if loop == "flip" && k >= 28 || loop == "climb" && k >= 60 {continue}
				if loop == "half" {
					if beat == 0 {sugar_note(edits, loop, "drive", k, 60, 99)}
					if beat == 2 {sugar_note(edits, loop, "snap", k, 58, 94)}
					continue
				}
				sugar_note(edits, loop, "drive", k, 60, 123 if beat == 0 else 118)
				if beat % 2 == 1 {sugar_note(edits, loop, "snap", k, 60, 108, 0, 9)}
				if loop == "climb" && k >= 32 {
					sugar_note(edits, loop, "snap", k + 2, 60 + (k - 32) / 4, 46 + k - 32)
					if k >= 48 {sugar_note(edits, loop, "snap", k + 3, 69, 54)}
				}
			}
		}
	}
	for i in 0 ..< 3 {sugar_note(edits, "flip", "snap", 28 + i, 60 + 2 * i, 93 - i * 13, 164)}
	sugar_note(edits, "half", "drive", 13, 59, 80)
	for loop in ([]string{"shuffle", "rush"}) {
		for i in 0 ..< 8 {
			k := 4 * i
			if loop == "rush" && i == 7 {break}
			sugar_note(
				edits,
				loop,
				"chrome",
				k + 2,
				60 + int(i % 4 == 3),
				94 if i % 2 == 0 else 79,
				375,
			)
			sugar_note(edits, loop, "chip", k + 3, 60, 61 if i % 2 == 0 else 43, 0, 24)
			if i % 2 == 1 || i == 2 {sugar_note(edits, loop, "chip", k + 1, 63, 52, 0, 27)}
			if i == 1 ||
			   i == 4 ||
			   i == 6 {sugar_note(edits, loop, "rim", k + 3, 60 if i != 4 else 65, 72, 0, 17)}
			if loop == "rush" ||
			   i == 7 {sugar_note(edits, loop, "chip", k + 3, 64, 37 + i * 4, 0, 125)}
		}
	}
	// F# minor / D major seventh / A add9 / E6. Leave the kick's first
	// transient uncovered and alternate the length of the offbeat bass notes.
	roots := [4]int{54, 62, 57, 52}
	voicings := [4][4]int{{57, 61, 66, 68}, {57, 61, 64, 66}, {57, 59, 61, 64}, {56, 59, 64, 66}}
	for r, bar in roots {
		t := bar * 16
		for part in ([]string{"spring", "resolve"}) {
			for k, i in ([]int{2, 5, 6, 10, 13, 14}) {
				keys := [6]int{r, r + 12, r, r, r + 7, r}
				strength := [6]int{118, 69, 101, 116, 76, 95}
				if i == 5 && bar % 2 == 1 {keys[i] = roots[(bar + 1) % 4] - 1}
				if i == 3 && part == "resolve" {keys[i] += 12}
				if i == 1 && bar == 2 {continue}
				if bar == 3 && i == 5 {continue}
				sugar_note(
					edits,
					part,
					"round",
					t + k,
					keys[i],
					strength[i],
					190 if k % 4 == 1 else 418,
				)
			}
		}
		sugar_note(edits, "low", "round", t, r, 92, 1280)
		sugar_note(edits, "low", "round", t + 8, r, 80, 710)
		for key, j in voicings[bar] {
			for k, i in ([]int{2, 5, 10, 14}) {
				if bar == 3 && k == 14 {continue}
				v := [4]int{98, 72, 93, 81}
				sugar_note(
					edits,
					"beam",
					"prism",
					t + k,
					key,
					v[i] - 3 * j,
					338 if i != 1 else 478,
					3 * j,
				)
			}
			sugar_note(edits, "cloud", "prism", t, key, 68 - 3 * j, 1600, 7 * j)
			sugar_note(edits, "cloud", "prism", t + 7, key, 61 - 2 * j, 931, 12 * j)
		}
		for k, j in ([]int{0, 3, 6, 9, 11, 14}) {
			index := [6]int{3, 1, 2, 0, 1, 2}
			sugar_note(
				edits,
				"bells",
				"crystal",
				t + k,
				voicings[bar][index[j]] + 12,
				72 - (j % 3) * 8,
				383,
			)
		}
	}
	// A two-beat question, clipped replies and a pitched-up final turn.
	Hook :: struct {
		step, pitch, gate, velocity: int,
	}
	hook := [?]Hook {
		{0, 73, 311, 112},
		{3, 76, 132, 94},
		{4, 78, 396, 116},
		{7, 81, 193, 103},
		{9, 80, 142, 88},
		{10, 76, 317, 109},
		{14, 73, 183, 82},
		{16, 69, 425, 109},
		{19, 73, 184, 98},
		{22, 76, 428, 109},
		{26, 73, 216, 86},
		{27, 71, 172, 91},
		{30, 69, 214, 79},
		{32, 73, 288, 112},
		{35, 76, 148, 94},
		{36, 81, 394, 114},
		{39, 80, 184, 102},
		{42, 76, 417, 104},
		{46, 73, 226, 93},
		{48, 71, 443, 113},
		{51, 68, 188, 89},
		{54, 71, 340, 103},
		{57, 76, 226, 96},
		{59, 80, 138, 98},
	}
	for phrase in ([]string{"hook", "answer", "bit"}) {
		for hit in hook {
			key := hit.pitch
			if phrase == "answer" && hit.step < 32 {key -= 12}
			if phrase == "answer" && hit.step >= 48 {continue}
			cut := phrase == "bit" && hit.step % 4 == 0
			sugar_note(
				edits,
				phrase,
				"vowel",
				hit.step,
				key,
				hit.velocity,
				98 if cut else hit.gate,
			)
			if cut {
				sugar_note(edits, phrase, "vowel", hit.step, key, 86, 93, 120)
				sugar_note(edits, phrase, "vowel", hit.step + 1, key + 12, 82, 136)
			}
			if hit.gate > 300 {sugar_note(edits, phrase, "vowel", hit.step + 3, key, 40, 133)}
		}
	}
	for key, i in ([]int{71, 68, 64, 68, 71, 76, 80}) {sugar_note(edits, "answer", "vowel", 48 + i * 2, key, 110 - 5 * i, 286)}
	for i in 0 ..< 12 {
		sugar_note(edits, "cuts", "vowel", i * 2, 61 + i / 3 * 3, 58 + 4 * i, 170)
		if i >= 8 {sugar_note(edits, "cuts", "vowel", i * 2 + 1, 73, 74, 110)}
	}
	for key, i in ([]int{81, 76, 73, 71}) {sugar_note(edits, "glint", "crystal", 24 + 2 * i, key, 82 - i * 9, 326)}
	sugar_note(edits, "flash", "spray", 0, 60, 96)
	sugar_note(edits, "rise", "lift", 0, 60, 106, model.BAR - 200)
	sugar_note(edits, "rise", "laser", 14, 66, 61)
	if why := session.apply(&s, {commands = list[:], origin = origin}); why != "" {return why}
	return publish_studio(&s, root, sounds[:], audio.sugar_sound)
}
