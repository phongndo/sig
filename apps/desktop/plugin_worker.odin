// Only explicit open, render and state actions start a child. The editor
// never loads native plug-in code. Each worker owns its arguments, bounded
// response and scratch files, and is joined before any UI state changes.
package main

import "../../src/api"
import "../../src/audio"
import "../../src/files"
import "../../src/model"
import m "../../src/monitor"
import "../../src/plugins"
import "../../src/pluginstate"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:time"
import "core:unicode/utf8"

PLUGIN_JSON_LIMIT :: 8 << 20
PLUGIN_STATE_LIMIT :: pluginstate.MAX_STATE_BYTES
PRESET_CHANGED :: "Project changed. Reopen Plug-ins to recall a preset."

Plugin_Task :: enum {
	Scan,
	Inspect,
	Window,
	Save,
	Preview,
	Add,
	Print,
}

Plugin_Parameter :: struct {
	id:                u32,
	name:              string,
	value, min, max:   f64,
	default_value:     f64 `json:"default"`,
	writable, stepped: bool,
	step:              f64,
}

Plugin_Reply :: struct {
	ok:                                  bool,
	format, id, name, vendor:            string,
	classes:                             []struct {
		id, name: string,
	},
	has_audio_input, has_note_input:     bool,
	parameters:                          []Plugin_Parameter,
	parameter_count:                     int,
	state_kind:                          string,
	output, clip, sample:                string,
	revision:                            int,
	track, lane, tap, media_sha256:      string,
	in_mix:                              Maybe(bool),
	mix_latency_frames, mix_tail_frames: Maybe(int),
	sample_rate, input_frames:           int,
	latency_frames, tail_frames:         int,
	tail_capped:                         bool,
	whole_pattern:                       bool,
	rendered_frames:                     int,
	clipped_frames:                      int,
	error:                               struct {
		message: string,
	},
}

Plugin_Job :: struct {
	capture:                              ^Preset_Data,
	preset:                               model.Plugin_Preset,
	arena:                                vm.Arena,
	task:                                 Plugin_Task,
	window_status:                        Window_Status,
	window_apply:                         bool,
	window_controls:                      []m.Control,
	monitor_port:                         ^m.Port,
	audition_port:                        ^m.Port,
	monitor_lead:                         int,
	monitor_tempo:                        int,
	cancel:                               bool,
	cli, dir, path, format, id, settings: string,
	root, source_id, filename, output:    string,
	track, saved:                         string,
	place_lane, freeze_lane:              bool,
	source_print:                         bool,
	parameter_serial:                     u64,
	printed_stamp:                        files.Reader_Stamp,
	in_mix:                               bool,
	base:                                 ^Snapshot,
	inode:                                u128,
	modified:                             time.Time,
	clip, lane:                           string,
	score:                                []byte,
	state_path:                           string,
	state:                                []byte, // owned by the inspected page, borrowed by subsequent jobs
	expected:                             map[u32]Saved_Control,
	key, duration, revision:              int,
	catalog:                              plugins.Catalog,
	reply:                                Plugin_Reply,
	preview:                              Preview,
	err:                                  string,
}

Saved_Control :: struct {
	value:    f64,
	required: bool,
}

@(private)
plugin_drop_base :: proc(job: ^Plugin_Job) {
	if job.base == nil {return}
	sync.atomic_sub(&job.base.borrows, 1)
	job.base = nil
}

@(private)
plugin_release :: proc(job: ^Plugin_Job) {
	if job == nil {return}
	plugin_drop_base(job)
	if job.dir != "" {_ = os.remove_all(job.dir)}
	free_capture(job.capture)
	vm.arena_destroy(&job.preview.arena)
	vm.arena_destroy(&job.arena)
	free(job)
}

@(private)
plugin_cli :: proc() -> string {
	if path, ok := os.lookup_env("SIG_CLI", context.allocator); ok {return path}
	dir, err := os.get_executable_directory(context.temp_allocator)
	if err != nil {return ""}
	when ODIN_OS == .Windows {
		// The portable GUI worker inherits redirected handles without flashing
		// a new console. Development builds may only have the CLI.
		worker := fmt.tprintf("%s/sig-worker.exe", dir)
		if os.exists(worker) {return strings.clone(worker, context.allocator)}
	}
	return fmt.aprintf("%s/%s", dir, "sig.exe" if ODIN_OS == .Windows else "sig")
}

@(private)
plugin_run :: proc(
	job: ^Plugin_Job,
	args: []string,
	stdout: ^os.File,
	timeout: time.Duration,
) -> string {
	if sync.atomic_load(&job.cancel) {return "Cancelled"}
	child, err := os.process_start({command = args, stdout = stdout})
	if err != nil {return "Cannot start the Sig CLI"}
	start := time.tick_now()
	for {
		state, wait_err := os.process_wait(child, 0)
		if wait_err == nil {
			if state.exit_code != 0 || !state.success {return "Plug-in process failed"}
			return ""
		}
		if wait_err != .Timeout {return "Cannot monitor plug-in process"}
		problem := ""
		if sync.atomic_load(&job.cancel) {problem = "Cancelled"}
		if time.tick_since(start) > timeout {problem = "Plug-in process timed out"}
		if size, _ := os.file_size(stdout);
		   size > PLUGIN_JSON_LIMIT {problem = "Plug-in response too large"}
		if problem != "" {
			_ = os.process_kill(child)
			_, _ = os.process_wait(child, 2 * time.Second)
			return problem
		}
		time.sleep(12 * time.Millisecond)
	}
}

@(private)
plugin_validate :: proc(job: ^Plugin_Job) -> string {
	r := &job.reply
	if !r.ok ||
	   r.format != job.format ||
	   r.id == "" ||
	   len(r.id) > 1024 ||
	   (job.id != "" && r.id != job.id) {
		return "Unexpected plug-in identity"
	}
	if (job.task == .Save ||
		   ((job.task == .Inspect || job.task == .Window) && len(job.state) > 0)) &&
	   r.state_kind != "native" &&
	   r.state_kind != "parameters" {return "Unexpected state response"}
	if job.task == .Save {
		if r.output != job.output {return "Unexpected state destination"}
		return ""
	}
	if job.task != .Inspect && job.task != .Window {
		if r.output != job.output || r.rendered_frames < 1 {return "Invalid bounce result"}
		mix_tail := 0
		if job.in_mix {
			latency, has_delay := r.mix_latency_frames.(int)
			tail, has_tail := r.mix_tail_frames.(int)
			if job.track == "" ||
			   (job.task != .Print && job.task != .Preview) ||
			   r.in_mix == nil ||
			   !r.in_mix.(bool) ||
			   !has_delay ||
			   latency < 0 ||
			   latency > audio.MAX_COMPENSATION_FRAMES ||
			   !has_tail ||
			   tail < 0 ||
			   tail > audio.MAX_STEM_SECONDS * RATE {
				return "Invalid full mix response"
			}
			mix_tail = tail
		} else if r.in_mix != nil || r.mix_latency_frames != nil || r.mix_tail_frames != nil {
			return "Unexpected full mix response"
		}
		tap := "pre-fader" if job.lane != "" else "post-fader"
		if job.source_print {
			if job.task != .Print ||
			   job.in_mix ||
			   job.track == "" ||
			   job.lane != "" ||
			   r.clip != "" ||
			   r.sample != "" ||
			   r.whole_pattern ||
			   job.place_lane ||
			   job.freeze_lane ||
			   job.settings != "" ||
			   !model.valid_preset_sha256(r.media_sha256) {return "Invalid source print"}
			if r.clipped_frames >
			   0 {return "Source print clipped. Reduce plug-in gain and save a new preset."}
			tap = "pre-insert"
		}
		if job.track != "" &&
		   (r.track != job.track ||
				   r.lane != job.lane ||
				   r.revision != job.revision ||
				   r.tap != tap ||
				   r.sample_rate != RATE ||
				   r.input_frames <= 0 ||
				   r.input_frames > audio.MAX_STEM_SECONDS * RATE ||
				   r.latency_frames < 0 ||
				   r.latency_frames > 10 * RATE ||
				   r.tail_frames < 0 ||
				   r.tail_frames > 10 * RATE ||
				   r.tail_capped && r.tail_frames != 10 * RATE ||
				   r.rendered_frames != r.input_frames + r.tail_frames + mix_tail ||
				   r.rendered_frames > audio.MAX_STEM_SECONDS * RATE ||
				   r.clipped_frames < 0 ||
				   r.clipped_frames > r.rendered_frames) {
			if job.source_print {return "Unexpected source print response"}
			return(
				"Unexpected MIDI lane render" if job.lane != "" else "Unexpected post-fader track render" \
			)
		}
		if job.clip != "" &&
		   (r.clip != job.clip ||
				   r.revision != job.revision ||
				   r.sample != job.lane ||
				   r.whole_pattern != (job.lane == "")) {return "Unexpected rendered score"}
		return ""
	}
	if len(r.classes) == 0 ||
	   len(r.classes) > 1024 ||
	   len(r.parameters) > 16384 ||
	   r.parameter_count != len(r.parameters) ||
	   r.name == "" {return "Invalid plug-in description"}
	found := false
	for entry in r.classes {
		if len(entry.id) == 0 || len(entry.id) > 1024 {return "Invalid class ID"}
		if entry.id == r.id {found = true}
	}
	if !found {return "Plug-in class not found"}
	seen := make(map[u32]bool)
	for p in r.parameters {
		if p.id in seen ||
		   p.max < p.min ||
		   p.value < p.min ||
		   p.value > p.max ||
		   p.default_value < p.min ||
		   p.default_value > p.max ||
		   math.is_inf(p.max - p.min) ||
		   (p.stepped && p.step <= 0) {return "Invalid plug-in parameter"}
		seen[p.id] = true
	}
	// An otherwise valid inspection reply can be stale after a slow load.
	if job.preset.id != "" && !plugin_same_project(job) {return PRESET_CHANGED}
	return ""
}

@(private)
plugin_same_project :: proc(job: ^Plugin_Job) -> bool {
	if job.base == nil {return false}
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	context.allocator = vm.arena_allocator(&scratch)
	info, err := os.lstat(fmt.aprintf("%s/project.json", job.root), context.allocator)
	if err != nil ||
	   job.inode != info.inode ||
	   job.modified != info.modification_time {return false}
	expected := job.base.validated.manifest
	raw, why := files.read_child(job.root, "project.json", len(expected))
	return why == "" && len(expected) > 0 && string(raw) == string(expected)
}

@(private)
plugin_print :: proc(job: ^Plugin_Job) -> string {
	if sync.atomic_load(&job.cancel) {return "Cancelled"}
	why: string
	job.saved, why = publish_track_print(job)
	return why
}

@(private)
plugin_execute :: proc(job: ^Plugin_Job) -> string {
	if job.task == .Scan {
		roots, why := plugins.user_roots()
		if why != "" {return why}
		job.catalog = plugins.scan(roots, {.VST3, .CLAP})
		return ""
	}
	if !os.is_absolute_path(job.path) || (job.format != "clap" && job.format != "vst3") {
		return "Choose a local CLAP or VST3 plug-in"
	}
	if job.track != "" {
		if !plugin_same_project(job) {return "Project changed. Reopen Plug-ins."}
		if job.task == .Print && job.output != "" {
			if job.freeze_lane ||
			   job.source_print {return "Reversible prints require a fresh render"}
			if problem := plugin_validate(job); problem != "" {return problem}
			return plugin_print(job)
		}
	}
	if job.cli == "" {job.cli = plugin_cli()}
	if !os.is_absolute_path(job.cli) || !os.is_file(job.cli) {
		return "Install sig beside the editor or set SIG_CLI to its absolute path"
	}
	dir, err := os.mkdir_temp("", "sig-plugin-*", context.allocator)
	if err != nil {return "Cannot create temporary plug-in folder"}
	job.dir = dir
	// Inspections retain bytes only. Also remove scratch on cancellation
	// and rejection, before handing the job back to the editor.
	inspect := job.task == .Inspect || job.task == .Window
	defer if inspect {
		_ = os.remove_all(job.dir)
		job.dir = ""
	}
	when ODIN_OS != .Windows {
		if os.chmod(dir, {.Read_User, .Write_User, .Execute_User}) !=
		   nil {return "Cannot secure temporary folder"}
	}
	response := fmt.aprintf("%s/response.json", dir)
	args: [dynamic]string
	command := "inspect" if inspect else "save-state" if job.task == .Save else "bounce"
	append(&args, job.cli, job.format, command, job.path, "--json")
	if job.id != "" {append(&args, "--plugin-id", job.id)}
	if job.freeze_lane || job.source_print {
		// A recalled page borrows the same state through the worker join.
		// Prove those exact bytes still belong to the linked preset before
		// running any third-party code. Reversible prints have no overrides.
		if job.task != .Print ||
		   job.freeze_lane && job.source_print ||
		   job.place_lane != job.freeze_lane ||
		   job.in_mix ||
		   job.track == "" ||
		   (job.lane != "") != job.freeze_lane ||
		   job.preset.id == "" ||
		   job.id != job.preset.class_id ||
		   job.format != job.preset.format ||
		   job.settings != "" ||
		   job.output != "" {return "Invalid preset print source"}
		data, why := api.read_preset(job.root, job.preset)
		if why != "" {return why}
		if string(data) != string(job.state) {return "Recall the saved preset before printing."}
	} else if job.task == .Inspect && job.preset.id != "" {
		data, why := api.read_preset(job.root, job.preset)
		if why != "" {return why}
		job.state, job.state_path = data, job.preset.name
	} else if job.task == .Inspect && job.state_path != "" {
		data, why := files.read(job.state_path, PLUGIN_STATE_LIMIT)
		if why != "" {return why}
		if len(data) == 0 {return "Empty plug-in state"}
		job.state = data
	}
	input := ""
	if job.source_print {
		append(&args, "--pre-insert", "--preset", job.preset.id)
	} else if len(job.state) > 0 {
		input = fmt.aprintf("%s/input.sigstate", dir)
		if why := files.publish(input, job.state); why != "" {return why}
	}
	if job.task == .Window {
		if why := plugin_window_run(job, input); why != "" {return why}
		input = fmt.aprintf("%s/verify.sigstate", dir)
		if why := files.publish(input, job.state); why != "" {return why}
	}
	if input != "" {append(&args, "--state", input)}
	timeout := 30 * time.Second
	if job.task == .Save {
		job.output = fmt.aprintf("%s/output.sigstate", dir)
	} else if !inspect {
		timeout = 120 * time.Second
		if job.track != "" {
			timeout = 600 * time.Second
			if job.in_mix {append(&args, "--in-mix")}
			if job.lane != "" {append(&args, "--lane", job.lane)}
			append(
				&args,
				"--project",
				job.root,
				"--track",
				job.track,
				"--expected-revision",
				fmt.aprintf("%d", job.revision),
				"--rate",
				fmt.aprintf("%d", RATE),
			)
		} else if len(job.score) > 0 {
			path := fmt.aprintf("%s/score.json", dir)
			if why := files.publish(path, job.score); why != "" {return why}
			append(&args, "--score", path, "--rate", fmt.aprintf("%d", RATE))
		} else if job.source_id != "" {
			if !model.valid_id(job.source_id) {return "Invalid source sample"}
			assets := files.subdir(job.root, "assets")
			if assets == files.INVALID {return "Cannot open project assets"}
			defer files.close(assets)
			raw, why := files.read_leaf(
				assets,
				fmt.aprintf("%s.wav", job.source_id),
				audio.MAX_FILE_BYTES,
			)
			if why != "" {return why}
			audio_input := fmt.aprintf("%s/input.wav", dir)
			if problem := files.publish(audio_input, raw); problem != "" {return problem}
			append(&args, audio_input)
		} else {
			append(&args, "--notes", fmt.aprintf("%d:100:0:%d", job.key, job.duration))
		}
		job.output = fmt.aprintf("%s/%s", dir, job.filename)
	}
	if !inspect {
		append(&args, "--output", job.output)
		if job.settings != "" {append(&args, "--set", job.settings)}
	}
	// Check the pinned document after reading and staging the state,
	// before any native module can run. A matching revision is insufficient.
	if job.preset.id != "" && !plugin_same_project(job) {return PRESET_CHANGED}
	// Odin passes this handle directly through STARTF_USESTDHANDLES on
	// Windows. The new process needs an inheritable stdout handle.
	flags := os.File_Flags{.Read, .Write, .Create, .Excl}
	when ODIN_OS == .Windows {flags += {.Inheritable}}
	stdout, open_err := os.open(response, flags, {.Read_User, .Write_User})
	if open_err != nil {return "Cannot create temporary response file"}
	status := plugin_run(job, args[:], stdout, timeout)
	os.close(stdout)
	if sync.atomic_load(&job.cancel) {return "Cancelled"}
	raw, why := files.read(response, PLUGIN_JSON_LIMIT)
	if job.track != "" {
		// Both timing values are required even when the processor reports zero.
		job.reply.revision, job.reply.latency_frames, job.reply.tail_frames = -1, -1, -1
		if job.source_print {job.reply.clipped_frames = -1}
	}
	if why != "" || json.unmarshal(raw, &job.reply, .JSON) != nil {
		if status != "" {return status}
		return "Invalid response from plug-in process"
	}
	if status != "" || !job.reply.ok {
		if job.reply.error.message != "" {return job.reply.error.message}
		if status != "" {return status}
		return "Plug-in process failed"
	}
	if problem := plugin_validate(job); problem != "" {return problem}
	if job.task == .Save {
		return plugin_publish_state(job, job.output)
	}
	if inspect {return ""}
	if job.track != "" {
		if !plugin_same_project(job) {return "Project changed during rendering. Reopen Plug-ins."}
		if job.task == .Print {return plugin_print(job)}
		if job.reply.rendered_frames >
		   PLUGIN_SAMPLE_FRAMES {return plugin_sample_limit(job.in_mix)}
	}
	wav, read_err := files.read(job.output, audio.MAX_FILE_BYTES)
	if read_err != "" {return "Expected a rendered WAV up to 16 MiB"}
	if job.track != "" {
		header := audio.header(RATE, 2, job.reply.rendered_frames)
		if len(wav) != len(header) + 4 * job.reply.rendered_frames ||
		   string(wav[:len(header)]) != string(header[:]) {return "Invalid track WAV format"}
	}
	if frames, msg := audio.source_frames(wav); msg != "" || frames != job.reply.rendered_frames {
		return "Invalid plug-in output WAV"
	}
	if job.task == .Preview {
		context.allocator = vm.arena_allocator(&job.preview.arena)
		plan, msg := audio.audition_bytes(wav, 60, RATE)
		if msg != "" {return strings.clone(msg, vm.arena_allocator(&job.arena))}
		job.preview.plan = plan
	}
	return ""
}

// Only the editor knows the chosen destination. Validate the entire staged
// envelope after a clean child exit, then atomically create a new file.
@(private)
plugin_publish_state :: proc(job: ^Plugin_Job, staged: string) -> string {
	if sync.atomic_load(&job.cancel) {return "Cancelled"}
	// The plugin job can retire as soon as the controller starts a save.
	// The page and project writer share this payload until both release it.
	context.allocator =
		vm.arena_allocator(&job.capture.arena) if job.capture != nil else context.allocator
	data, why := files.read(staged, PLUGIN_STATE_LIMIT)
	if why != "" {return "Cannot read staged plug-in state"}
	state, problem := pluginstate.decode(job.format, job.id, data)
	if problem != "" {return problem}
	if job.expected != nil {
		for value in state.controls {
			want, ok := job.expected[value.id]
			if !ok || want.value != value.value {return "Unexpected saved instrument control"}
			delete_key(&job.expected, value.id)
		}
		for _, want in job.expected {
			if want.required || !state.native {return "Missing saved instrument control"}
		}
	}
	if job.capture != nil {
		if sync.atomic_load(&job.cancel) {return "Cancelled"}
		job.capture.bytes = data
		job.reply.state_kind = "native" if state.native else "parameters"
		return ""
	}
	writer, err := files.begin(job.state_path)
	if err != "" {return err}
	defer files.discard(&writer)
	if !files.write(&writer, data) {return "Cannot write plug-in state"}
	if sync.atomic_load(&job.cancel) {return "Cancelled"}
	if why = files.commit(&writer); why != "" {return why}
	job.reply.state_kind = "native" if state.native else "parameters"
	return ""
}

@(private)
plugin_worker :: proc(job: ^Plugin_Job) {
	context.allocator = vm.arena_allocator(&job.arena)
	if err := plugin_execute(job); err != "" {job.err = strings.clone(err)}
}

// A filesystem-safe, human-readable basename for the imported asset.
@(private)
plugin_filename :: proc(source, name: string) -> string {
	text := name
	if source != "" {text = fmt.tprintf("%s - %s", sample_name(source), name)}
	buffer: [116]byte
	n := 0
	for ch in text {
		if ch < 32 || ch == 127 || strings.contains_rune("\\/:*?\"<>|", ch) {continue}
		encoded, width := utf8.encode_rune(ch)
		if n + width > len(buffer) {break}
		n += copy(buffer[n:], encoded[:width])
	}
	title := strings.trim(string(buffer[:n]), " .")
	if title == "" {title = "Bounce"}
	return fmt.aprintf("Sig - %s.wav", title)
}
