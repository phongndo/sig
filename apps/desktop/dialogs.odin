package main

import "core:c"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:thread"
import "core:time"
import s "vendor:sdl3"

Dialog_Kind :: enum {
	Recording,
	AudioTrack,
	Destination,
	Open,
	New,
	Sample,
	Midi,
	MidiExpression,
	PluginLoad,
	PluginSave,
	LibraryDir,
	PluginDir,
}

@(private = "file")
DIALOG_PATH_CAP :: 4096

@(private = "file")
Dialog_State :: enum u32 {
	Idle,
	Launching,
	Pending,
	Writing,
	Ready,
}

// Single-flight bounded mailbox handed to SDL's async C callback. All state
// transitions use seq_cst atomics:
//   main thread: Idle -> Launching -> Pending (or Launching -> Idle on setup error)
//   callback:    Pending -> Writing -> Ready  (may run synchronously or on a foreign thread)
//   main thread: Ready -> Idle
@(private = "file")
Dialog_Mailbox :: struct {
	state:  Dialog_State,
	kind:   Dialog_Kind,
	length: int,
	path:   [DIALOG_PATH_CAP]byte,
}

@(private = "file")
Dialog_Spec :: struct {
	kind:     s.FileDialogType,
	title:    cstring,
	accept:   cstring,
	filters:  [^]s.DialogFileFilter,
	nfilters: i64,
}

// Static FFI storage:
// 1) SDL_dialog.h requires filter arrays to stay valid until the async callback fires.
// 2) show_dialog/poll_dialog carry no state pointer and SDL's callback may fire from a
//    foreign thread after show_dialog returns, so one bounded file-private mailbox gives
//    a stable nonallocating address for the process lifetime.
@(private = "file", rodata)
RECORDING_FILTERS := [1]s.DialogFileFilter{{name = "Audio recordings", pattern = "wav;mp3;flac"}}

@(private = "file", rodata)
PROJECT_FILTERS := [1]s.DialogFileFilter{{name = "Sig project", pattern = "sigproj"}}

@(private = "file", rodata)
SAMPLE_FILTERS := [1]s.DialogFileFilter{{name = "WAV audio", pattern = "wav"}}

@(private = "file", rodata)
MIDI_FILTERS := [1]s.DialogFileFilter{{name = "MIDI score", pattern = "mid;midi"}}

@(private = "file", rodata)
STATE_FILTERS := [1]s.DialogFileFilter{{name = "Sig plug-in state", pattern = "sigstate"}}

@(private = "file")
dialog_box: Dialog_Mailbox

dialog_pending :: proc() -> bool {return sync.atomic_load(&dialog_box.state) != .Idle}

@(private = "file")
dialog_spec :: proc(kind: Dialog_Kind) -> Dialog_Spec {
	switch kind {
	case .LibraryDir:
		return {kind = .OPENFOLDER, title = "Choose Sample Library", accept = "Choose"}
	case .PluginDir:
		return {kind = .OPENFOLDER, title = "Choose Plug-in Folder", accept = "Choose"}
	case .Open:
		// .sigproj bundles are directories; SDL ignores filters for OPENFOLDER.
		return {kind = .OPENFOLDER, title = "Open Sig Project (.sigproj)", accept = "Open"}
	case .Recording, .AudioTrack:
		return {
			kind = .OPENFILE,
			title = "Import Audio Track" if kind == .AudioTrack else "Select a Local Recording",
			accept = "Import" if kind == .AudioTrack else "Next",
			filters = &RECORDING_FILTERS[0],
			nfilters = len(RECORDING_FILTERS),
		}
	case .New, .Destination:
		return {
			kind = .SAVEFILE,
			title = "New Sig Project",
			accept = "Create",
			filters = &PROJECT_FILTERS[0],
			nfilters = len(PROJECT_FILTERS),
		}
	case .Midi, .MidiExpression:
		return {
			kind = .OPENFILE,
			title = "Import MIDI with Expression · New MIDI-only Tracks" if kind == .MidiExpression else "Import MIDI with Selected Sound",
			accept = "Import",
			filters = &MIDI_FILTERS[0],
			nfilters = len(MIDI_FILTERS),
		}
	case .Sample:
		return {
			kind = .OPENFILE,
			title = "Import WAV Sample",
			accept = "Import",
			filters = &SAMPLE_FILTERS[0],
			nfilters = len(SAMPLE_FILTERS),
		}
	case .PluginLoad, .PluginSave:
		load := kind == .PluginLoad
		return {
			kind = .OPENFILE if load else .SAVEFILE,
			title = "Load Trusted Plug-in State" if load else "Save New Plug-in State",
			accept = "Load" if load else "Save",
			filters = &STATE_FILTERS[0],
			nfilters = len(STATE_FILTERS),
		}
	}
	unreachable()
}

@(private = "file")
build_dialog_props :: proc(
	window: ^s.Window,
	spec: Dialog_Spec,
) -> (
	props: s.PropertiesID,
	ok: bool,
) {
	props = s.CreateProperties()
	if props == 0 {return 0, false}
	if window != nil && !s.SetPointerProperty(props, s.PROP_FILE_DIALOG_WINDOW_POINTER, window) {
		s.DestroyProperties(props)
		return 0, false
	}
	if spec.filters != nil && spec.nfilters > 0 {
		if !s.SetPointerProperty(props, s.PROP_FILE_DIALOG_FILTERS_POINTER, spec.filters) ||
		   !s.SetNumberProperty(props, s.PROP_FILE_DIALOG_NFILTERS_NUMBER, spec.nfilters) {
			s.DestroyProperties(props)
			return 0, false
		}
	}
	if spec.kind != .SAVEFILE &&
	   !s.SetBooleanProperty(props, s.PROP_FILE_DIALOG_MANY_BOOLEAN, false) {
		s.DestroyProperties(props)
		return 0, false
	}
	if !s.SetStringProperty(props, s.PROP_FILE_DIALOG_TITLE_STRING, spec.title) ||
	   !s.SetStringProperty(props, s.PROP_FILE_DIALOG_ACCEPT_STRING, spec.accept) {
		s.DestroyProperties(props)
		return 0, false
	}
	return props, true
}

@(private = "file")
dialog_begin :: proc(box: ^Dialog_Mailbox, kind: Dialog_Kind) -> bool {
	if _, ok := sync.atomic_compare_exchange_strong(&box.state, .Idle, .Launching); !ok {
		return false
	}
	box.kind = kind
	box.length = 0
	return true
}

@(private = "file")
dialog_arm :: proc(box: ^Dialog_Mailbox) {
	sync.atomic_store(&box.state, .Pending)
}

@(private = "file")
dialog_abort :: proc(box: ^Dialog_Mailbox) {
	box.length = 0
	sync.atomic_store(&box.state, .Idle)
}

@(private = "file")
dialog_finish :: proc "contextless" (box: ^Dialog_Mailbox, filelist: [^]cstring) {
	if box == nil {return}
	if _, ok := sync.atomic_compare_exchange_strong(&box.state, .Pending, .Writing); !ok {
		return
	}
	box.length = 0
	if filelist != nil && filelist[0] != nil {
		src := ([^]byte)(filelist[0])
		n := 0
		for n < len(box.path) && src[n] != 0 {
			box.path[n] = src[n]
			n += 1
		}
		// Reject paths exceeding DIALOG_PATH_CAP rather than silently truncating them.
		if n < len(box.path) || src[n] == 0 {
			box.length = n
		}
	}
	sync.atomic_store(&box.state, .Ready)
}

@(private = "file")
on_dialog_result :: proc "c" (userdata: rawptr, filelist: [^]cstring, _: c.int) {
	dialog_finish((^Dialog_Mailbox)(userdata), filelist)
}

@(private = "file")
dialog_poll :: proc(box: ^Dialog_Mailbox) -> (kind: Dialog_Kind, path: string, ready: bool) {
	if sync.atomic_load(&box.state) != .Ready {return}
	kind = box.kind
	if box.length > 0 {
		cloned, err := strings.clone(string(box.path[:box.length]), context.temp_allocator)
		if err == nil {path = cloned}
	}
	box.length = 0
	sync.atomic_store(&box.state, .Idle)
	return kind, path, true
}

// Launch one native async SDL3 dialog on the main thread. Returns false if a dialog
// is already in flight or awaiting poll_dialog(), or if SDL properties cannot be built.
show_dialog :: proc(window: ^s.Window, kind: Dialog_Kind) -> bool {
	if !dialog_begin(&dialog_box, kind) {return false}
	spec := dialog_spec(kind)
	props, ok := build_dialog_props(window, spec)
	if !ok {
		dialog_abort(&dialog_box)
		return false
	}
	defer s.DestroyProperties(props)
	dialog_arm(&dialog_box)
	// SDL reads props synchronously before launching the async OS panel (or invoking the
	// callback synchronously on immediate error), matching SDL_ShowOpenFileDialog.
	s.ShowFileDialogWithProperties(spec.kind, on_dialog_result, &dialog_box, props)
	return true
}

// Poll for a completed dialog result on the main thread. Copies any chosen path into
// context.temp_allocator; returns empty path on cancel, error, or overlong path.
poll_dialog :: proc() -> (kind: Dialog_Kind, path: string, ready: bool) {
	return dialog_poll(&dialog_box)
}

@(test)
dialog_props :: proc(t: ^testing.T) {
	show_fn: proc(_: ^s.Window, _: Dialog_Kind) -> bool = show_dialog
	poll_fn: proc() -> (Dialog_Kind, string, bool) = poll_dialog
	testing.expect(t, show_fn != nil && poll_fn != nil)

	_, idle_path, idle_ready := poll_dialog()
	testing.expect(t, !idle_ready && idle_path == "")

	sentinel: int
	fake_window := (^s.Window)(&sentinel)

	open_spec := dialog_spec(.Open)
	testing.expect(
		t,
		open_spec.kind == .OPENFOLDER && open_spec.filters == nil && open_spec.nfilters == 0,
	)
	open_props, open_ok := build_dialog_props(fake_window, open_spec)
	if !testing.expect(t, open_ok && open_props != 0) {return}
	defer s.DestroyProperties(open_props)
	testing.expect(
		t,
		s.GetPointerProperty(open_props, s.PROP_FILE_DIALOG_WINDOW_POINTER, nil) ==
		rawptr(fake_window),
	)
	testing.expect(
		t,
		s.GetPointerProperty(open_props, s.PROP_FILE_DIALOG_FILTERS_POINTER, nil) == nil,
	)
	testing.expect(t, !s.GetBooleanProperty(open_props, s.PROP_FILE_DIALOG_MANY_BOOLEAN, true))
	testing.expect(
		t,
		s.GetStringProperty(open_props, s.PROP_FILE_DIALOG_TITLE_STRING, nil) == open_spec.title,
	)
	testing.expect(
		t,
		s.GetStringProperty(open_props, s.PROP_FILE_DIALOG_ACCEPT_STRING, nil) == open_spec.accept,
	)

	new_spec := dialog_spec(.New)
	testing.expect(t, new_spec.kind == .SAVEFILE && new_spec.nfilters == 1)
	new_props, new_ok := build_dialog_props(nil, new_spec)
	if !testing.expect(t, new_ok && new_props != 0) {return}
	defer s.DestroyProperties(new_props)
	testing.expect(
		t,
		s.GetPointerProperty(new_props, s.PROP_FILE_DIALOG_WINDOW_POINTER, nil) == nil,
	)
	new_filters := ([^]s.DialogFileFilter)(
		s.GetPointerProperty(new_props, s.PROP_FILE_DIALOG_FILTERS_POINTER, nil),
	)
	testing.expect(t, new_filters != nil && new_filters[0].pattern == "sigproj")
	testing.expect(t, s.GetNumberProperty(new_props, s.PROP_FILE_DIALOG_NFILTERS_NUMBER, 0) == 1)

	score_spec := dialog_spec(.MidiExpression)
	testing.expect(t, score_spec.kind == .OPENFILE && score_spec.nfilters == 1)
	testing.expect(t, score_spec.filters == dialog_spec(.Midi).filters)
	testing.expect(t, strings.contains(string(score_spec.title), "Expression"))
	sample_spec := dialog_spec(.Sample)
	for kind in ([2]Dialog_Kind{.PluginLoad, .PluginSave}) {
		spec := dialog_spec(kind)
		testing.expect(t, spec.kind == (.OPENFILE if kind == .PluginLoad else .SAVEFILE))
		testing.expect(t, spec.nfilters == 1 && spec.filters[0].pattern == "sigstate")
	}
	testing.expect(t, sample_spec.kind == .OPENFILE && sample_spec.nfilters == 1)
	sample_props, sample_ok := build_dialog_props(fake_window, sample_spec)
	if !testing.expect(t, sample_ok && sample_props != 0) {return}
	defer s.DestroyProperties(sample_props)
	sample_filters := ([^]s.DialogFileFilter)(
		s.GetPointerProperty(sample_props, s.PROP_FILE_DIALOG_FILTERS_POINTER, nil),
	)
	testing.expect(t, sample_filters != nil && sample_filters[0].pattern == "wav")
	testing.expect(
		t,
		s.GetNumberProperty(sample_props, s.PROP_FILE_DIALOG_NFILTERS_NUMBER, 0) == 1,
	)
	testing.expect(t, !s.GetBooleanProperty(sample_props, s.PROP_FILE_DIALOG_MANY_BOOLEAN, true))
}

@(test)
dialog_mailbox :: proc(t: ^testing.T) {
	box: Dialog_Mailbox

	// Idle poll reports not ready.
	_, path, ready := dialog_poll(&box)
	testing.expect(t, !ready && path == "")

	// Abort from Launching returns mailbox to Idle.
	testing.expect(t, dialog_begin(&box, .Open))
	testing.expect(t, !dialog_begin(&box, .New))
	dialog_abort(&box)

	// Single outstanding dialog, first path copied to temp_allocator, duplicate callback ignored.
	testing.expect(t, dialog_begin(&box, .Sample))
	dialog_arm(&box)
	testing.expect(t, !dialog_begin(&box, .Open))
	_, _, ready = dialog_poll(&box)
	testing.expect(t, !ready)

	chosen := [3]cstring{"/tmp/élan/kick 01.wav", "/tmp/ignored.wav", nil}
	on_dialog_result(&box, &chosen[0], 0)
	// Duplicate callback and overlapping launch are both rejected while Ready.
	duplicate := [2]cstring{"/tmp/overwrite.wav", nil}
	on_dialog_result(&box, &duplicate[0], 0)
	testing.expect(t, !dialog_begin(&box, .New))

	kind: Dialog_Kind
	kind, path, ready = dialog_poll(&box)
	testing.expect(t, ready && kind == .Sample && path == "/tmp/élan/kick 01.wav")
	testing.expect(t, raw_data(path) != &box.path[0])

	// Polling again returns not ready; subsequent dialog reuses mailbox without clobbering prior temp copy.
	_, _, ready = dialog_poll(&box)
	testing.expect(t, !ready)

	// Cancel: non-nil filelist whose first element is nil.
	testing.expect(t, dialog_begin(&box, .Open))
	dialog_arm(&box)
	canceled := [1]cstring{nil}
	on_dialog_result(&box, &canceled[0], -1)
	cancel_kind, cancel_path, cancel_ready := dialog_poll(&box)
	testing.expect(t, cancel_ready && cancel_kind == .Open && cancel_path == "")
	testing.expect(t, path == "/tmp/élan/kick 01.wav")

	// Error: nil filelist.
	testing.expect(t, dialog_begin(&box, .New))
	dialog_arm(&box)
	on_dialog_result(&box, nil, -1)
	err_kind, err_path, err_ready := dialog_poll(&box)
	testing.expect(t, err_ready && err_kind == .New && err_path == "")

	// Exact capacity path succeeds.
	exact_buf: [DIALOG_PATH_CAP + 1]byte
	for i in 0 ..< DIALOG_PATH_CAP {exact_buf[i] = 'a'}
	exact_list := [2]cstring{cstring(&exact_buf[0]), nil}
	testing.expect(t, dialog_begin(&box, .Open))
	dialog_arm(&box)
	on_dialog_result(&box, &exact_list[0], -1)
	exact_kind, exact_path, exact_ready := dialog_poll(&box)
	testing.expect(t, exact_ready && exact_kind == .Open && len(exact_path) == DIALOG_PATH_CAP)

	// Overlong path is rejected as empty rather than truncated.
	over_buf: [DIALOG_PATH_CAP + 2]byte
	for i in 0 ..< DIALOG_PATH_CAP + 1 {over_buf[i] = 'b'}
	over_list := [2]cstring{cstring(&over_buf[0]), nil}
	testing.expect(t, dialog_begin(&box, .New))
	dialog_arm(&box)
	on_dialog_result(&box, &over_list[0], 0)
	over_kind, over_path, over_ready := dialog_poll(&box)
	testing.expect(t, over_ready && over_kind == .New && over_path == "")
}

@(test)
dialog_foreign_thread :: proc(t: ^testing.T) {
	Job :: struct {
		box:  ^Dialog_Mailbox,
		path: cstring,
	}
	box: Dialog_Mailbox
	testing.expect(t, dialog_begin(&box, .Open))
	dialog_arm(&box)

	job := Job {
		box  = &box,
		path = "/tmp/foreign/demo.sigproj",
	}
	worker := thread.create_and_start_with_poly_data(&job, proc(j: ^Job) {
		list := [2]cstring{j.path, nil}
		on_dialog_result(j.box, &list[0], -1)
	})
	if !testing.expect(t, worker != nil) {return}
	defer {
		thread.join(worker)
		thread.destroy(worker)
	}

	for _ in 0 ..< 200 {
		kind, path, ready := dialog_poll(&box)
		if ready {
			testing.expect(t, kind == .Open && path == "/tmp/foreign/demo.sigproj")
			return
		}
		time.sleep(1 * time.Millisecond)
	}
	testing.expect(t, false, "foreign-thread dialog callback did not complete")
}
