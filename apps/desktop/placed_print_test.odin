package main

import "../../src/audio"
import "../../src/files"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

// A successful child reply is insufficient for automatic placement. A
// different, equally long WAV could replace the print before the UI polls.
@(test)
printed_lane_identity :: proc(t: ^testing.T) {
	dir, err := os.mkdir_temp("", "sig-place-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer delete(dir)
	defer os.remove_all(dir)
	e: Editor
	if !init_composer(t, &e, dir) {return}
	defer close_editor(&e)
	if !testing.expect(
		t,
		edit(
			&e,
			`{"op":"track.create","id":"lead","name":"Lead"},{"op":"sound.create","id":"lane","kind":"midi","name":"Score"}`,
		),
	) {return}
	rev := e.current.revision
	b := &e.plugin
	b.active, b.input, b.scope = true, .Song, .InMix
	b.revision, b.modified, b.inode = rev, e.modified, e.inode
	b.source_len = copy(b.source[:], "lane")
	b.song_track = mix_id("lead")
	stage := fmt.tprintf("%s/stage.wav", dir)
	frames :: 512
	data: [44 + frames * 4]byte
	h := audio.header(RATE, 2, frames)
	copy(data[:], h[:])
	data[47] = 16
	if !testing.expect_value(t, files.publish(stage, data[:]), "") {return}
	job := Plugin_Job {
		task = .Print,
		base = e.current,
		root = e.root,
		output = stage,
		filename = "part.wav",
		revision = rev,
		inode = e.inode,
		modified = e.modified,
		track = "lead",
		lane = "lane",
		place_lane = true,
		reply = {sample_rate = RATE, rendered_frames = frames},
	}
	{
		context.allocator = vm.arena_allocator(&job.arena)
		why: string
		job.saved, why = publish_track_print(&job)
		if !testing.expect(t, why == "" && job.printed_stamp != {}, why) {
			vm.arena_destroy(&job.arena)
			return
		}
	}
	defer vm.arena_destroy(&job.arena)
	// Neither a clipped render nor a stale source can start a placement.
	job.reply.clipped_frames = 1
	plugin_song_place(&e, &job)
	testing.expect(t, b.status.error && b.active && !record_busy(&e))
	job.reply.clipped_frames = 0
	job.revision += 1
	plugin_song_place(&e, &job)
	testing.expect(t, b.status.error && b.active && !record_busy(&e))
	job.revision = rev
	// Make the replacement valid PCM. Verify the reader identity prevents
	// importing someone else's file even though the name and size match.
	data[47] = 23
	path := fmt.tprintf("%s/%s", e.root, job.saved)
	if !testing.expect_value(t, files.publish(path, data[:], true), "") {return}
	plugin_song_place(&e, &job)
	if !testing.expect(t, !b.active && record_busy(&e) && wait_placement(&e)) {return}
	hint := string(e.hint[:e.hint_size])
	testing.expect(
		t,
		e.error &&
		strings.contains(hint, "renders/") &&
		strings.contains(hint, "changed before placement") &&
		e.current.revision == rev &&
		len(e.current.project.audio_clips) == 0 &&
		os.exists(path),
		hint,
	)
}
