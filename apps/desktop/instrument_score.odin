package main

import "../../src/files"
import smf "../../src/midi"
import bridge "../../src/monitor"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"

#assert(bridge.MAX_PLAYED_GESTURES == smf.MAX_PLAYED_GESTURES)
#assert(bridge.MAX_PLAYED_NOTES == smf.MAX_PLAYED_NOTES)

Take_Score :: struct {
	notes: int,
	issue: enum {
		None,
		Invalid,
		Write,
		Notes_Only,
	},
}

// The tap has been withdrawn and the WAV has committed. Work only on
// private metadata. The independent .mid can never replace a user's file.
save_take_score :: proc(j: ^Capture_Job, dir: files.Directory, frames: int) -> Take_Score {
	take, why := instrument_job_performance(j)
	if why != "" || take.frames != frames {return {issue = .Invalid}}
	if len(take.notes) == 0 {return {}}
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	notes := make([]smf.Played_Note, len(take.notes))
	for n, i in take.notes {
		notes[i] = {n.start_frame, n.duration_frames, n.pitch, n.velocity, n.channel}
	}
	expression := smf.Expression {
		edges = take.edges,
	}
	expression.gestures = make([]smf.Played_Gesture, len(take.gestures))
	for g, i in take.gestures {
		expression.gestures[i] = {g.frame, g.order, g.status, g.first, g.second}
	}
	result := Take_Score {
		notes = len(notes),
	}
	if take.expression_lost {result.issue = .Notes_Only}
	data, err := smf.export_performance(
		notes,
		frames,
		RATE,
		j.clock.tempo,
		j.clock.meter,
		expression,
	)
	if err != "" && len(expression.gestures) > 0 {
		// Mirroring channel 1 onto Typing can exceed the SMF budget.
		// A controller failure must never cost the player their notes.
		data, err = smf.export_performance(notes, frames, RATE, j.clock.tempo, j.clock.meter)
		result.issue = .Notes_Only
	}
	if err != "" {return {issue = .Invalid}}
	if files.publish_leaf(dir, score_leaf(j.leaf), data) != "" {return {issue = .Write}}
	return result
}

@(private)
score_leaf :: proc(leaf: string) -> string {
	return fmt.tprintf("%s.mid", strings.trim_suffix(leaf, ".wav"))
}

instrument_receipt :: proc(e: ^Editor, j: ^Placement, name: string) {
	_, leaf := os.split_path(j.path)
	score := e.recorder.score
	message := fmt.tprintf("Recorded on %s   ·   recordings/%s", name, leaf)
	switch score.issue {
	case .None:
		if score.notes > 0 {
			message = fmt.tprintf(
				"Recorded on %s   ·   %d note%s in recordings/%s",
				name,
				score.notes,
				"" if score.notes == 1 else "s",
				score_leaf(leaf),
			)
		}
	case .Notes_Only:
		message = "WAV and notes saved   ·   MIDI expression omitted"
	case .Invalid:
		message = "Audio saved   ·   The note data was incomplete. No MIDI file written."
	case .Write:
		message = "Audio saved   ·   Could not write the MIDI file in recordings."
	}
	notice(e, message, score.issue != .None)
	if e.plugin.active && !e.plugin.status.error {e.plugin.status = e.report}
}
