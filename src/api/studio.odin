// A playable template, made entirely with normal editing commands. Publish
// the manifest last so a failed import never exposes a half-loaded song.
package api

import "../audio"
import "../files"
import "../model"
import "../session"
import "../store"
import "core:fmt"
import "core:os"

studio :: proc(root, name, origin: string) -> string {
	sounds := [8][2]string {
		{"kick", "Velvet Kick"},
		{"snare", "Paper Snare"},
		{"hat", "Closed Hat"},
		{"clap", "Room Clap"},
		{"shaker", "Seed Shaker"},
		{"sub", "Round Sub"},
		{"keys", "Glass Keys"},
		{"pluck", "Felt Mallet"},
	}
	s := session.create(name)
	edits: [dynamic]session.Command
	for sound in sounds {append(&edits, session.Import{sound.x, sound.y})}
	// Account for the 240-frame overlap so each loop traverses an integer
	// number of fundamental periods (60 at C4 and 12 at C3, rounded).
	append(
		&edits,
		session.Sample_Loop{"keys", 19200, 30448},
		session.Sample_Loop{"sub", 4800, 9443},
	)
	append(&edits, session.Tempo{106000})
	for t, i in ([]session.Mixer_Set{{"kit", -7, 0}, {"bass", -11, 0}, {"chords", -14, -0.16}, {"motif", -13, 0.28}}) {
		names := [4]string{"Drums", "Sub bass", "Electric piano", "Mallets"}
		append(&edits, session.Track_Create{t.track, names[i]}, t)
	}
	Part :: struct {
		id, name, track: string,
		bars:            int,
		starts:          []int,
	}
	for part in ([]Part{{"main", "Pocket", "kit", 2, {0, 2, 4}}, {"fill", "Turnaround", "kit", 2, {6}}, {"low", "Undertow", "bass", 2, {0, 4}}, {"lift", "Lift", "bass", 2, {2, 6}}, {"air", "Afterglow", "chords", 4, {0, 4}}, {"call", "Call", "motif", 1, {1, 5}}, {"answer", "Response", "motif", 2, {2, 6}}}) {
		append(&edits, session.Pattern_Create{part.id, part.name, part.bars})
		for at in part.starts {
			append(
				&edits,
				session.Clip_Insert {
					fmt.aprintf("%s-%d", part.id, at),
					part.track,
					part.id,
					at * model.BAR,
					nil,
				},
			)
		}
	}
	hit :: proc(
		list: ^[dynamic]session.Command,
		pattern, sound: string,
		step, key, velocity: int,
	) {
		duration: Maybe(int)
		if sound == "keys" {duration = int(9 if step % 16 == 0 else 4) * (model.BAR / 16)}
		if sound == "sub" {duration = model.BAR / 8}
		if sound == "pluck" {duration = model.BAR / 8}
		append(
			list,
			session.Note_Insert {
				pattern,
				fmt.aprintf("n%d", len(list)),
				sound,
				step * model.BAR / 16,
				key,
				velocity,
				duration,
			},
		)
	}
	for part in ([]string{"main", "fill"}) {
		for step in ([]int{0, 3, 6, 10, 14, 16, 19, 23, 26}) {hit(&edits, part, "kick", step, 60, 112 if step % 4 == 0 else 86)}
		for step in ([]int{4, 12, 20, 28}) {hit(&edits, part, "snare", step, 60, 107)}
		for step in ([]int{12, 28}) {hit(&edits, part, "clap", step, 60, 85)}
		for i in 0 ..< 16 {hit(&edits, part, "hat", 2 * i, 60, 56 if i % 2 == 0 else 87)}
		for step in ([]int{1, 5, 7, 11, 15, 17, 21, 25, 27, 29}) {hit(&edits, part, "shaker", step, 60, 70)}
		if part == "fill" {
			for step in ([]int{22, 25, 29, 30, 31}) {hit(&edits, part, "snare", step, 60, 42 + (step - 22) * 7)}
		}
	}
	for step, i in ([]int{0, 6, 10, 14, 16, 19, 23, 26, 30}) {
		low := [9]int{62, 62, 69, 60, 58, 65, 58, 60, 61}
		lift := [9]int{65, 65, 60, 64, 60, 60, 67, 64, 57}
		hit(&edits, "low", "sub", step, low[i], 104)
		hit(&edits, "lift", "sub", step, lift[i], 101)
	}
	chords := [4][4]int{{62, 65, 69, 76}, {58, 65, 69, 72}, {60, 65, 69, 76}, {60, 64, 67, 74}}
	for chord, bar in chords {
		for key, i in chord {
			hit(&edits, "air", "keys", bar * 16, key, 90 - 4 * i)
			hit(&edits, "air", "keys", bar * 16 + 10, key, 53 - 3 * i)
		}
	}
	for step, i in ([]int{2, 5, 8, 11, 14}) {
		notes := [5]int{81, 76, 72, 74, 69}
		hit(&edits, "call", "pluck", step, notes[i], 95 - i * 5)
	}
	for step, i in ([]int{4, 7, 10, 14, 18, 23, 26}) {
		notes := [7]int{69, 72, 76, 77, 74, 67, 76}
		hit(&edits, "answer", "pluck", step, notes[i], 88)
	}
	if why := session.apply(&s, {commands = edits[:], origin = origin}); why != "" {return why}
	return publish_studio(&s, root, sounds[:], audio.percussion)
}

publish_studio :: proc(
	s: ^session.State,
	root: string,
	sounds: [][2]string,
	synth: proc(_: string) -> ([]byte, string),
) -> string {
	if os.mkdir(root) !=
	   nil {return "cannot create project (destination exists or parent is missing)"}
	assets, renders := fmt.aprintf("%s/assets", root), fmt.aprintf("%s/renders", root)
	created: [dynamic]string
	success := false
	defer if !success {
		for file in created {os.remove(file)}
		os.remove(assets)
		os.remove(renders)
		os.remove(root)
	}
	if os.mkdir(assets) != nil || os.mkdir(renders) != nil {return "cannot create project folders"}
	for sound in sounds {
		data, why := synth(sound.x)
		if why != "" {return why}
		path := fmt.aprintf("%s/%s.wav", assets, sound.x)
		if err := files.publish(path, data); err != "" {return err}
		append(&created, path)
	}
	if err := store.save(root, s, true); err != "" {return err}
	success = true
	return ""
}
