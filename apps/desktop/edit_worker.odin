package main

import "../../src/api"
import "../../src/audio"
import "../../src/files"
import "core:fmt"
import vm "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"

// One writer. An active request has no references to mutable UI state.
// The UI owns the deferred feedback and queue through completion.
Editor_Writes :: struct {
	enabled:     bool,
	job:         ^Edit_Job,
	feedback:    Edit_Feedback,
	queue:       [16]Edit_Intent,
	count:       int,
	refused:     Report,
	import_file: Deferred_File,
}

// The capture worker fills a private arena. The page and writer can then
// share up to 8 MiB of immutable state. Only the UI changes the reference
// count, before thread start and after join. Closing a page cannot end a save.
Preset_Data :: struct {
	owners: int,
	arena:  vm.Arena,
	bytes:  []byte,
}

@(private)
new_capture :: proc() -> ^Preset_Data {
	p := new(Preset_Data)
	p.owners = 1
	return p
}

@(private)
free_capture :: proc(p: ^Preset_Data) {
	if p == nil {return}
	assert(p.owners > 0)
	p.owners -= 1
	if p.owners != 0 {return}
	vm.arena_destroy(&p.arena)
	free(p)
}

Edit_Job :: struct {
	stamp:              files.Reader_Stamp,
	capture:            ^Preset_Data,
	worker:             ^thread.Thread,
	root, method, args: string,
	base, result:       ^Snapshot,
	listen:             Listen_State,
	receipt:            api.Commit,
	report:             Report,
}

Edit_Feedback :: struct {
	arena:               vm.Arena,
	apply:               proc(_: ^Editor, _: rawptr),
	data:                rawptr,
	clip, row, page:     int,
	timeline, piano:     Time_Window,
	keys, tracks, steps: f64,
	view:                View,
	take_through:        u64,
	restore_audio:       bool,
}

edit_busy :: proc(e: ^Editor) -> bool {return e.writes.job != nil}

@(private)
edit_refuse :: proc(e: ^Editor, why: string) {
	notice(e, why, true)
	if edit_busy(e) {e.writes.refused = e.report}
}

// Both interactive and synchronous callers run the same transaction.
// Only the reserved slot holds strings retained by the API receipt.
@(private)
write_snapshot :: proc(j: ^Edit_Job, grants: api.Grants = {}) {
	slot := j.result
	vm.arena_free_all(&slot.arena)
	context.allocator = vm.arena_allocator(&slot.arena)
	prior := &j.base.validated if j.base != nil else nil
	if !invoke(
		j.root,
		&j.report,
		j.method,
		strings.clone(j.args),
		&j.receipt,
		prior,
		grants,
	) {return}
	slot.validated = j.receipt.validated
	assert(j.receipt.state.project != nil)
	compile_snapshot(j.root, slot, j.receipt.state, &j.listen)
}

@(private)
edit_worker :: proc(j: ^Edit_Job) {
	write_snapshot(
		j,
		{
			preset_state = j.capture.bytes if j.capture != nil else nil,
			take_stamp = &j.stamp if j.stamp != {} else nil,
		},
	)
}

// Specialized imports still need immediate results and their own grants.
// Never let them race a pending revision. Noninteractive callers have no
// event loop and use this synchronous entry for ordinary gestures too.
commit :: proc(e: ^Editor, method, args: string, grants: api.Grants = {}) -> bool {
	if edit_busy(e) {edit_refuse(e, "Finish saving the edit first"); return false}
	j := Edit_Job {
		root   = e.root,
		method = method,
		args   = args,
		base   = e.current,
		result = snapshot_slot(e),
		listen = e.listen,
	}
	write_snapshot(&j, grants)
	if j.report.error {e.report = j.report; return false}
	e.modified, e.inode = j.receipt.modified, j.receipt.inode
	present(e, j.result, true)
	return true
}

@(private)
edit_release :: proc(e: ^Editor, published: bool) {
	w := &e.writes
	j := w.job
	if !published {audio.release_assets(&j.result.assets)}
	sync.atomic_sub(&j.base.borrows, 1)
	sync.atomic_sub(&j.result.borrows, 1)
	delete(j.args)
	free_capture(j.capture)
	delete(j.listen.lanes)
	free(j)
	vm.arena_destroy(&w.feedback.arena)
	w.feedback = {}
	w.job = nil
}

@(private)
submit_edit :: proc(
	e: ^Editor,
	method, args: string,
	capture: ^Preset_Data = nil,
	stamp := files.Reader_Stamp{},
) -> bool {
	w := &e.writes
	if !w.enabled {
		identity := stamp
		return commit(
			e,
			method,
			args,
			{
				preset_state = capture.bytes if capture != nil else nil,
				take_stamp = &identity if identity != {} else nil,
			},
		)
	}
	if edit_busy(e) {
		edit_refuse(e, "Edit not applied   ·   Wait for the pending save")
		return false
	}
	if record_busy(e) {
		notice(e, "Finish the take or audio import before editing", true)
		return false
	}
	j := new(Edit_Job)
	if capture != nil {capture.owners += 1}
	j.capture, j.stamp = capture, stamp
	j.root, j.method, j.args = e.root, method, strings.clone(args)
	j.base, j.result = e.current, snapshot_slot(e)
	sync.atomic_add(&j.base.borrows, 1)
	sync.atomic_add(&j.result.borrows, 1)
	j.listen.bus = e.listen.bus
	j.listen.lanes = slice.clone_to_dynamic(e.listen.lanes[:])
	w.job = j
	f := &w.feedback
	f.clip, f.row, f.page, f.view = e.grid.clip_index, e.grid.row, e.grid.page, e.view
	f.timeline, f.piano = e.nav.timeline, e.nav.piano
	f.steps = e.nav.step_motion.offset
	f.keys, f.tracks = e.nav.keys.motion.offset, e.nav.tracks.motion.offset
	j.worker = thread.create_and_start_with_poly_data(j, edit_worker)
	if j.worker == nil {
		edit_release(e, false)
		notice(e, "Could not start the edit worker", true)
		return false
	}
	notice(e, "")
	return true
}

edit :: proc(e: ^Editor, commands: string) -> bool {
	if commands == "" {return false}
	args := fmt.tprint(
		`{"version":1,"expected_revision":`,
		e.current.revision,
		`,"commands":[`,
		commands,
		`]}`,
		sep = "",
	)
	return submit_edit(e, "apply", args)
}

// Copy only self-contained values (indices, IDs and selections). Never
// borrow a string, slice or pointer from the input event's temporary arena.
@(private)
After_Edit :: struct($T: typeid) {
	value: T,
	apply: proc(_: ^Editor, _: T),
}

@(private)
on_edited :: proc(e: ^Editor, value: $T, callback: proc(_: ^Editor, _: T)) {
	if !edit_busy(e) {callback(e, value); return}
	f := &e.writes.feedback
	data := new(After_Edit(T), vm.arena_allocator(&f.arena))
	data^ = {value, callback}
	f.data = data
	f.apply = proc(e: ^Editor, raw: rawptr) {
		p := cast(^After_Edit(T))raw
		p.apply(e, p.value)
	}
}

edit_after :: proc(e: ^Editor, commands: string, value: $T, callback: proc(_: ^Editor, _: T)) {
	if edit(e, commands) {on_edited(e, value, callback)}
}

edit_poll :: proc(e: ^Editor, closing := false) -> bool {
	w := &e.writes
	j := w.job
	if j == nil {return false}
	if !closing &&
	   (e.drag.action.op != .None || e.rename.active || !thread.is_done(j.worker)) {return false}
	thread.join(j.worker)
	thread.destroy(j.worker)
	ok := !j.report.error
	if ok {
		// The commit is durable even if navigation suppresses UI feedback
		// or another writer advances the project before we publish it.
		if w.feedback.take_through != 0 {take_saved(&e.take, w.feedback.take_through)}
		// External clients can replace the manifest while compilation runs.
		info, why := os.lstat(e.manifest, context.temp_allocator)
		if why != nil ||
		   e.current != j.base ||
		   info.inode != j.receipt.inode ||
		   info.modification_time != j.receipt.modified {
			notice(
				&j.report,
				"Project changed after save   ·   Reload to see the latest edit",
				true,
			)
			ok = false
		}
	}
	if ok {
		e.modified, e.inode = j.receipt.modified, j.receipt.inode
		f := &w.feedback
		focused :=
			f.view == e.view &&
			f.clip == e.grid.clip_index &&
			f.row == e.grid.row &&
			f.page == e.grid.page &&
			f.timeline == e.nav.timeline &&
			f.piano == e.nav.piano &&
			f.steps == e.nav.step_motion.offset &&
			f.keys == e.nav.keys.motion.offset &&
			f.tracks == e.nav.tracks.motion.offset &&
			!e.nav.pinching
		present(e, j.result, true)
		if !closing && focused && f.apply != nil {f.apply(e, f.data)}
	} else {
		if w.feedback.restore_audio && e.current == j.base && !closing {publish(&e.rt, e.current)}
		sync.atomic_store(&j.base.mix_row, 0)
		e.report = j.report
		if w.count >
		   0 {notice(e, fmt.tprintf("%s   ·   %d pending edits cancelled", string(e.hint[:e.hint_size]), w.count), true)}
		w.count = 0
	}
	edit_release(e, ok)
	if e.plugin.bank.saving {preset_finished(e, ok)}
	if ok {resume_edits(e)}
	if !edit_busy(e) {
		finish_file(e, ok && !e.error)
		if w.refused.error && !e.error {e.report = w.refused}
		w.refused = {}
	}
	return true
}

@(private)
finish_edits :: proc(e: ^Editor) {
	for edit_busy(e) {edit_poll(e, true)}
}
