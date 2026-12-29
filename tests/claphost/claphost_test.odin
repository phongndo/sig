package claphost_tests

import "../../src/claphost"
import "core:dynlib"
import "core:fmt"
import "core:math"
import "core:os"
import "core:sync"
import "core:testing"

@(private)
Fixture_Handle :: struct {
	path:     string,
	temp_dir: string,
	owned:    bool,
}

// The fixture libraries have static plug-in state. Serialize even
// caller-supplied images under the default parallel test runner.
@(private)
fixture_lock: sync.Mutex

@(private)
acquire_fixture :: proc(t: ^testing.T, kind := "clap") -> (fh: Fixture_Handle, ok: bool) {
	sync.mutex_lock(&fixture_lock)
	defer if !ok {sync.mutex_unlock(&fixture_lock)}
	env := "SIG_VST3_FIXTURE" if kind == "vst3" else "SIG_CLAP_FIXTURE"
	if env_path, found := os.lookup_env(env, context.allocator); found {
		if len(env_path) > 0 {
			return Fixture_Handle{path = env_path, owned = true}, true
		}
		delete(env_path)
	}

	when ODIN_OS == .Darwin {
		return cached_fixture(t, kind)
	} else {
		return build_fixture(t, kind)
	}
}

@(private)
build_fixture :: proc(t: ^testing.T, kind: string) -> (Fixture_Handle, bool) {
	tmp, err := os.mkdir_temp("", "sig-claphost-fixture-*", context.allocator)
	if !testing.expect(t, err == nil, "mkdir_temp for fixture") {return {}, false}

	out_path := fmt.aprintf("%s/fixture.%s", tmp, dynlib.LIBRARY_FILE_EXTENSION)
	out_flag := fmt.aprintf("-out:%s", out_path)
	defer delete(out_flag)

	src := "tests/vst3host/fixture" if kind == "vst3" else "tests/claphost/fixture"
	cmd := []string{"odin", "build", src, "-build-mode:shared", out_flag}
	state, stdout, stderr, exec_err := os.process_exec(
		os.Process_Desc{command = cmd},
		context.allocator,
	)
	defer delete(stdout)
	defer delete(stderr)

	if exec_err != nil || !state.success {
		msg := fmt.tprintf("failed to build fixture: %v %s", exec_err, string(stderr))
		testing.expect(t, false, msg)
		delete(out_path)
		_ = os.remove_all(tmp)
		delete(tmp)
		return {}, false
	}

	when ODIN_OS == .Darwin {
		if kind == "vst3" {
			// bundleEntry requires a real CFBundleRef on Darwin.
			defer delete(out_path)
			bundle := fmt.aprintf("%s/Fixture.vst3", tmp)
			PLIST :: `<plist version="1.0"><dict>
<key>CFBundleExecutable</key><string>Fixture</string>
<key>CFBundlePackageType</key><string>BNDL</string>
<key>CFBundleIdentifier</key><string>dev.sig.fixture.vst3</string>
<key>CFBundleVersion</key><string>1</string>
</dict></plist>`
			built :=
				os.mkdir_all(fmt.tprintf("%s/Contents/MacOS", bundle)) == nil &&
				os.write_entire_file(fmt.tprintf("%s/Contents/Info.plist", bundle), PLIST) ==
					nil &&
				os.rename(out_path, fmt.tprintf("%s/Contents/MacOS/Fixture", bundle)) == nil
			if !testing.expect(t, built, "create VST3 bundle") {
				delete(bundle)
				_ = os.remove_all(tmp)
				delete(tmp)
				return {}, false
			}
			return Fixture_Handle{path = bundle, temp_dir = tmp, owned = true}, true
		}
	}
	return Fixture_Handle{path = out_path, temp_dir = tmp, owned = true}, true
}

@(private)
release_fixture :: proc(fh: ^Fixture_Handle) {
	destroy_fixture(fh)
	sync.mutex_unlock(&fixture_lock)
}

@(private)
destroy_fixture :: proc(fh: ^Fixture_Handle) {
	if len(fh.temp_dir) > 0 {
		_ = os.remove_all(fh.temp_dir)
		delete(fh.temp_dir)
	}
	if fh.owned && len(fh.path) > 0 {
		delete(fh.path)
	}
	fh^ = {}
}

@(test)
abi_layout_invariants :: proc(t: ^testing.T) {
	// Verified on 64-bit Darwin/Linux against CLAP 1.2.10 C headers via clang.
	testing.expect_value(t, size_of(claphost.Version), 12)
	testing.expect_value(t, size_of(claphost.Plugin_Entry), 40)
	testing.expect_value(t, offset_of(claphost.Plugin_Entry, init), 16)
	testing.expect_value(t, offset_of(claphost.Plugin_Entry, get_factory), 32)

	testing.expect_value(t, size_of(claphost.Host), 88)
	testing.expect_value(t, offset_of(claphost.Host, host_data), 16)
	testing.expect_value(t, offset_of(claphost.Host, get_extension), 56)

	testing.expect_value(t, size_of(claphost.Plugin_Descriptor), 88)
	testing.expect_value(t, offset_of(claphost.Plugin_Descriptor, id), 16)
	testing.expect_value(t, offset_of(claphost.Plugin_Descriptor, features), 80)

	testing.expect_value(t, size_of(claphost.Plugin), 96)
	testing.expect_value(t, offset_of(claphost.Plugin, process), 72)
	testing.expect_value(t, offset_of(claphost.Plugin, on_main_thread), 88)

	testing.expect_value(t, size_of(claphost.Plugin_Factory), 24)
	testing.expect_value(t, size_of(claphost.Audio_Buffer), 32)
	testing.expect_value(t, size_of(claphost.Event_Header), 16)
	testing.expect_value(t, size_of(claphost.Event_Midi), 24)
	testing.expect_value(t, offset_of(claphost.Event_Midi, data), 18)
	testing.expect_value(t, size_of(claphost.Event_Note), 40)
	testing.expect_value(t, offset_of(claphost.Event_Note, velocity), 32)

	testing.expect_value(t, size_of(claphost.Event_Param_Value), 56)
	testing.expect_value(t, offset_of(claphost.Event_Param_Value, cookie), 24)
	testing.expect_value(t, offset_of(claphost.Event_Param_Value, value), 48)

	testing.expect_value(t, size_of(claphost.Process), 64)
	testing.expect_value(t, offset_of(claphost.Process, audio_inputs), 24)
	testing.expect_value(t, offset_of(claphost.Process, out_events), 56)

	testing.expect_value(t, size_of(claphost.Param_Info_ABI), 1320)
	testing.expect_value(t, offset_of(claphost.Param_Info_ABI, min_value), 1296)
	testing.expect_value(t, size_of(claphost.Audio_Port_Info), 288)
	testing.expect_value(t, size_of(claphost.Note_Port_Info), 268)
}

@(test)
open_rejects_invalid_and_non_regular_paths :: proc(t: ^testing.T) {
	_, err := claphost.open("")
	testing.expect_value(t, err, claphost.Error.Invalid_Path)

	_, err = claphost.open("bad\x00path.dylib")
	testing.expect_value(t, err, claphost.Error.Invalid_Path)

	_, err = claphost.open("/nonexistent/sig-claphost-missing.dylib")
	testing.expect_value(t, err, claphost.Error.Not_Regular_File)

	tmp, merr := os.mkdir_temp("", "sig-claphost-paths-*", context.allocator)
	if !testing.expect(t, merr == nil) {return}
	defer {
		_ = os.remove_all(tmp)
		delete(tmp)
	}

	// Directory rejected (no scanning).
	_, err = claphost.open(tmp)
	testing.expect_value(t, err, claphost.Error.Not_Regular_File)

	// Empty regular file rejected.
	empty_file := fmt.aprintf("%s/empty.clap", tmp)
	defer delete(empty_file)
	testing.expect(t, os.write_entire_file(empty_file, []byte{}) == nil)
	_, err = claphost.open(empty_file)
	testing.expect_value(t, err, claphost.Error.Not_Regular_File)

	// Non-library regular file fails dlopen cleanly.
	bogus_file := fmt.aprintf("%s/bogus.clap", tmp)
	defer delete(bogus_file)
	testing.expect(
		t,
		os.write_entire_file(bogus_file, transmute([]byte)string("not a dylib")) == nil,
	)
	_, err = claphost.open(bogus_file)
	testing.expect_value(t, err, claphost.Error.Load_Failed)

	// Symlink rejected before dlopen.
	link_path := fmt.aprintf("%s/link.clap", tmp)
	defer delete(link_path)
	if ODIN_OS != .Windows && testing.expect(t, os.symlink(bogus_file, link_path) == nil) {
		_, err = claphost.open(link_path)
		testing.expect_value(t, err, claphost.Error.Not_Regular_File)
	}
}

@(test)
effect_full_lifecycle_planar_inplace_and_params :: proc(t: ^testing.T) {
	fh, ok := acquire_fixture(t)
	if !ok {return}
	defer release_fixture(&fh)

	mod, err := claphost.open(fh.path)
	if !testing.expect_value(t, err, claphost.Error.None) {return}
	defer {
		cerr := claphost.close(&mod)
		testing.expect_value(t, cerr, claphost.Error.None)
	}

	testing.expect_value(t, claphost.descriptor_count(&mod), 5)
	d0, derr := claphost.descriptor(&mod, 0)
	testing.expect_value(t, derr, claphost.Error.None)
	testing.expect_value(t, d0.id, "dev.sig.test.gain")
	testing.expect_value(t, d0.name, "Sig Test Gain")
	testing.expect(t, d0.is_audio_effect)
	testing.expect(t, !d0.is_instrument)

	_, oob_err := claphost.descriptor(&mod, claphost.descriptor_count(&mod))
	testing.expect_value(t, oob_err, claphost.Error.Out_Of_Range)

	inst, cerr := claphost.create(&mod, "dev.sig.test.gain")
	if !testing.expect_value(t, cerr, claphost.Error.None) {return}

	testing.expect_value(t, claphost.instance_id(inst), "dev.sig.test.gain")
	testing.expect_value(t, claphost.instance_name(inst), "Sig Test Gain")
	testing.expect_value(t, claphost.instance_state(inst), claphost.State.Initialized)
	saved: [12]byte
	_, _, why := claphost.save_native(inst, saved[:11])
	testing.expect(t, why != "")
	n, captured, save_err := claphost.save_native(inst, saved[:])
	testing.expect(t, save_err == "" && captured && n == len(saved))
	testing.expect(t, claphost.restore_native(inst, saved[:11]) != "")
	testing.expect(t, claphost.restore_native(inst, saved[:]) == "")
	ports := claphost.instance_ports(inst)
	testing.expect_value(t, ports.audio_in_count, u32(1))
	testing.expect_value(t, ports.audio_out_count, u32(1))
	testing.expect(t, ports.supports_in_place)

	// Cannot unload module while instance is alive.
	testing.expect_value(t, claphost.close(&mod), claphost.Error.Instances_Active)

	// Query parameter info & default value while deactivated.
	pc, pc_err := claphost.param_count(inst)
	testing.expect_value(t, pc_err, claphost.Error.None)
	testing.expect_value(t, pc, 1)

	pinfo, pi_err := claphost.param_info(inst, 0)
	testing.expect_value(t, pi_err, claphost.Error.None)
	testing.expect_value(t, pinfo.id, claphost.Id(1))
	testing.expect_value(t, claphost.param_info_name(&pinfo), "Gain")
	testing.expect_value(t, claphost.param_info_module(&pinfo), "Utility")
	testing.expect_value(t, pinfo.default_value, 1.0)

	val, pv_err := claphost.param_value(inst, 1)
	testing.expect_value(t, pv_err, claphost.Error.None)
	testing.expect_value(t, val, 1.0)

	// Flush parameter while deactivated (and trigger host callback/request_flush sentinel 1.75).
	flush_in := [1]claphost.Param_Event {
		{sample_offset = 0, param_id = 1, value = 1.75, cookie = pinfo.cookie},
	}
	flush_out: [4]claphost.Event
	written, dropped, ferr := claphost.flush_params(inst, flush_in[:], flush_out[:])
	testing.expect_value(t, ferr, claphost.Error.None)
	testing.expect_value(t, written, 1)
	testing.expect_value(t, dropped, 0)
	if ev, is_pv := flush_out[0].(claphost.Param_Event); testing.expect(t, is_pv) {
		testing.expect_value(t, ev.param_id, claphost.Id(1))
		testing.expect_value(t, ev.value, 1.75)
	}

	reqs := claphost.take_host_requests(inst)
	testing.expect(t, reqs.callback_requested)
	testing.expect(t, reqs.params_flush_requested)
	testing.expect_value(t, claphost.dispatch_main_thread_callback(inst), claphost.Error.None)

	val, pv_err = claphost.param_value(inst, 1)
	testing.expect_value(t, pv_err, claphost.Error.None)
	testing.expect_value(t, val, 1.75)

	// Activate -> flush while active-idle -> start processing.
	testing.expect_value(t, claphost.activate(inst, 48_000, 1, 64), claphost.Error.None)
	testing.expect_value(t, claphost.instance_state(inst), claphost.State.Active)

	flush_half := [1]claphost.Param_Event{{sample_offset = 0, param_id = 1, value = 0.5}}
	_, _, ferr = claphost.flush_params(inst, flush_half[:])
	testing.expect_value(t, ferr, claphost.Error.None)

	testing.expect_value(t, claphost.start_processing(inst), claphost.Error.None)
	testing.expect_value(t, claphost.instance_state(inst), claphost.State.Processing)

	// Separate planar f32 stereo block with mid-block sample-accurate parameter event.
	in_l := [8]f32{1, 1, 1, 1, 1, 1, 1, 1}
	in_r := [8]f32{-2, -2, -2, -2, -2, -2, -2, -2}
	out_l: [8]f32
	out_r: [8]f32

	in_ev := [1]claphost.Event {
		claphost.Param_Event{sample_offset = 4, param_id = 1, value = 2.0, cookie = pinfo.cookie},
	}
	out_ev: [4]claphost.Event
	res, perr := claphost.process(
		inst,
		8,
		claphost.Stereo_Buffer{left = in_l[:], right = in_r[:]},
		claphost.Stereo_Buffer{left = out_l[:], right = out_r[:]},
		in_ev[:],
		out_ev[:],
	)
	testing.expect_value(t, perr, claphost.Error.None)
	testing.expect_value(t, res.status, claphost.Process_Status.Continue)
	testing.expect_value(t, res.out_written, 1)
	testing.expect_value(t, res.out_dropped, 0)
	for i in 0 ..< 4 {
		testing.expect_value(t, out_l[i], f32(0.5))
		testing.expect_value(t, out_r[i], f32(-1.0))
	}
	for i in 4 ..< 8 {
		testing.expect_value(t, out_l[i], f32(2.0))
		testing.expect_value(t, out_r[i], f32(-4.0))
	}

	// In-place stereo f32 block (gain is now 2.0).
	ip_l := [4]f32{0.25, -0.5, 0.75, 1.0}
	ip_r := [4]f32{-0.25, 0.5, -0.75, -1.0}
	ip_buf := claphost.Stereo_Buffer {
		left  = ip_l[:],
		right = ip_r[:],
	}
	res, perr = claphost.process(inst, 4, ip_buf, ip_buf)
	testing.expect_value(t, perr, claphost.Error.None)
	testing.expect_value(t, ip_l[0], f32(0.5))
	testing.expect_value(t, ip_l[1], f32(-1.0))
	testing.expect_value(t, ip_l[2], f32(1.5))
	testing.expect_value(t, ip_l[3], f32(2.0))
	testing.expect_value(t, ip_r[0], f32(-0.5))
	testing.expect_value(t, ip_r[3], f32(-2.0))

	// Strict lifecycle teardown order.
	testing.expect_value(t, claphost.reset(inst), claphost.Error.None)
	testing.expect_value(t, claphost.stop_processing(inst), claphost.Error.None)
	testing.expect_value(t, claphost.deactivate(inst), claphost.Error.None)
	testing.expect_value(t, claphost.destroy(inst), claphost.Error.None)
}

@(test)
instrument_note_events_and_audio_output :: proc(t: ^testing.T) {
	fh, ok := acquire_fixture(t)
	if !ok {return}
	defer release_fixture(&fh)

	mod, err := claphost.open(fh.path)
	if !testing.expect_value(t, err, claphost.Error.None) {return}
	defer {
		testing.expect_value(t, claphost.close(&mod), claphost.Error.None)
	}

	d1, derr := claphost.descriptor(&mod, 1)
	testing.expect_value(t, derr, claphost.Error.None)
	testing.expect_value(t, d1.id, "dev.sig.test.tone")
	testing.expect_value(t, d1.name, "Sig Test Tone")
	testing.expect(t, d1.is_instrument)
	testing.expect(t, !d1.is_audio_effect)

	inst, cerr := claphost.create(&mod, "dev.sig.test.tone")
	if !testing.expect_value(t, cerr, claphost.Error.None) {return}
	defer {
		testing.expect_value(t, claphost.teardown(inst), claphost.Error.None)
	}

	ports := claphost.instance_ports(inst)
	testing.expect_value(t, ports.audio_in_count, u32(0))
	testing.expect_value(t, ports.audio_out_count, u32(1))
	testing.expect_value(t, ports.note_in_count, u32(1))

	testing.expect_value(t, claphost.activate(inst, 44_100, 1, 64), claphost.Error.None)
	testing.expect_value(t, claphost.start_processing(inst), claphost.Error.None)

	// Note On at frame 2, Level change at frame 4, Note Off at frame 6.
	events := [3]claphost.Event {
		claphost.Note_Event {
			sample_offset = 2,
			kind = .Note_On,
			note_id = 42,
			port_index = 0,
			channel = 0,
			key = 60,
			velocity = 0.8,
		},
		claphost.Param_Event{sample_offset = 4, param_id = 10, value = 1.0},
		claphost.Note_Event {
			sample_offset = 6,
			kind = .Note_Off,
			note_id = 42,
			port_index = 0,
			channel = 0,
			key = 60,
			velocity = 0.0,
		},
	}

	out_l, out_r: [8]f32
	out_ev: [4]claphost.Event
	res, perr := claphost.process(
		inst,
		8,
		{},
		claphost.Stereo_Buffer{left = out_l[:], right = out_r[:]},
		events[:],
		out_ev[:],
	)
	testing.expect_value(t, perr, claphost.Error.None)
	testing.expect_value(t, res.status, claphost.Process_Status.Continue)

	// Frames 0..1: silent; 2..3: 0.8 * 0.5 = 0.4; 4..5: 0.8 * 1.0 = 0.8; 6..7: silent.
	testing.expect_value(t, out_l[0], f32(0))
	testing.expect_value(t, out_l[1], f32(0))
	testing.expect_value(t, out_l[2], f32(0.4))
	testing.expect_value(t, out_r[2], f32(-0.2))
	testing.expect_value(t, out_l[4], f32(0.8))
	testing.expect_value(t, out_r[4], f32(-0.4))
	testing.expect_value(t, out_l[6], f32(0))
	testing.expect_value(t, out_l[7], f32(0))

	// Output events: param echo at 4 + Note_End at 6.
	testing.expect_value(t, res.out_written, 2)
	if ne, is_ne := out_ev[1].(claphost.Note_Event); testing.expect(t, is_ne) {
		testing.expect_value(t, ne.kind, claphost.Note_Event_Kind.Note_End)
		testing.expect_value(t, ne.note_id, i32(42))
		testing.expect_value(t, ne.key, i16(60))
		testing.expect_value(t, ne.sample_offset, u32(6))
	}

	// Instrument rejects unexpected audio input.
	unexpected := claphost.Stereo_Buffer {
		left  = out_l[:],
		right = out_r[:],
	}
	_, uerr := claphost.process(inst, 8, unexpected, unexpected)
	testing.expect_value(t, uerr, claphost.Error.Unexpected_Audio_Input)
}

@(test)
strict_bounds_state_and_failure_paths :: proc(t: ^testing.T) {
	fh, ok := acquire_fixture(t)
	if !ok {return}
	defer release_fixture(&fh)

	mod, err := claphost.open(fh.path)
	if !testing.expect_value(t, err, claphost.Error.None) {return}
	defer {
		testing.expect_value(t, claphost.close(&mod), claphost.Error.None)
	}

	// Unknown plugin id rejected.
	_, uerr := claphost.create(&mod, "dev.sig.test.unknown")
	testing.expect_value(t, uerr, claphost.Error.Plugin_Not_Found)

	// Plugin whose init() returns false must clean up cleanly (no leaked active_instances).
	_, ferr := claphost.create(&mod, "dev.sig.test.fail_init")
	testing.expect_value(t, ferr, claphost.Error.Init_Failed)

	// Separate-only effect must reject in-place buffers.
	sep, serr := claphost.create(&mod, "dev.sig.test.separate")
	if !testing.expect_value(t, serr, claphost.Error.None) {return}
	defer {
		testing.expect_value(t, claphost.teardown(sep), claphost.Error.None)
	}
	testing.expect(t, !claphost.instance_ports(sep).supports_in_place)

	// Invalid activation bounds rejected before ABI call.
	testing.expect_value(t, claphost.activate(sep, 0, 1, 64), claphost.Error.Invalid_Argument)
	testing.expect_value(
		t,
		claphost.activate(sep, math.nan_f64(), 1, 64),
		claphost.Error.Invalid_Argument,
	)
	testing.expect_value(t, claphost.activate(sep, 48_000, 0, 64), claphost.Error.Invalid_Argument)
	testing.expect_value(
		t,
		claphost.activate(sep, 48_000, 64, 32),
		claphost.Error.Invalid_Argument,
	)
	testing.expect_value(
		t,
		claphost.activate(sep, 48_000, 1, claphost.MAX_BLOCK_FRAMES + 1),
		claphost.Error.Invalid_Argument,
	)

	// Out-of-order lifecycle transitions rejected.
	testing.expect_value(t, claphost.start_processing(sep), claphost.Error.Invalid_State)
	testing.expect_value(t, claphost.deactivate(sep), claphost.Error.Invalid_State)

	testing.expect_value(t, claphost.activate(sep, 48_000, 4, 16), claphost.Error.None)
	testing.expect_value(t, claphost.activate(sep, 48_000, 4, 16), claphost.Error.Invalid_State)
	testing.expect_value(t, claphost.destroy(sep), claphost.Error.Invalid_State)

	in_l, in_r, out_l, out_r: [16]f32
	in_buf := claphost.Stereo_Buffer {
		left  = in_l[:8],
		right = in_r[:8],
	}
	out_buf := claphost.Stereo_Buffer {
		left  = out_l[:8],
		right = out_r[:8],
	}

	// Process before start_processing rejected.
	_, perr := claphost.process(sep, 8, in_buf, out_buf)
	testing.expect_value(t, perr, claphost.Error.Invalid_State)

	testing.expect_value(t, claphost.start_processing(sep), claphost.Error.None)

	// Cannot deactivate, destroy, or flush while processing.
	testing.expect_value(t, claphost.deactivate(sep), claphost.Error.Invalid_State)
	testing.expect_value(t, claphost.destroy(sep), claphost.Error.Invalid_State)
	_, _, fl_err := claphost.flush_params(sep, nil)
	testing.expect_value(t, fl_err, claphost.Error.Invalid_State)

	// Frame bounds, missing input, aliased channels, partial overlap, in-place unsupported.
	_, perr = claphost.process(sep, 2, in_buf, out_buf)
	testing.expect_value(t, perr, claphost.Error.Buffer_Invalid)
	_, perr = claphost.process(sep, 8, {}, out_buf)
	testing.expect_value(t, perr, claphost.Error.Missing_Audio_Input)
	_, perr = claphost.process(
		sep,
		8,
		in_buf,
		claphost.Stereo_Buffer{left = out_l[:8], right = out_l[:8]},
	)
	testing.expect_value(t, perr, claphost.Error.Buffer_Invalid)
	_, perr = claphost.process(
		sep,
		8,
		claphost.Stereo_Buffer{left = out_l[2:10], right = in_r[:8]},
		out_buf,
	)
	testing.expect_value(t, perr, claphost.Error.Buffer_Invalid)
	_, perr = claphost.process(sep, 8, out_buf, out_buf)
	testing.expect_value(t, perr, claphost.Error.In_Place_Unsupported)

	// Invalid events rejected before ABI call: unsorted, OOB offset, NaN, bad note key.
	unsorted := [2]claphost.Event {
		claphost.Param_Event{sample_offset = 5, param_id = 1, value = 1.0},
		claphost.Param_Event{sample_offset = 2, param_id = 1, value = 0.5},
	}
	_, perr = claphost.process(sep, 8, in_buf, out_buf, unsorted[:])
	testing.expect_value(t, perr, claphost.Error.Event_Invalid)

	oob_ev := [1]claphost.Event{claphost.Param_Event{sample_offset = 8, param_id = 1, value = 1.0}}
	_, perr = claphost.process(sep, 8, in_buf, out_buf, oob_ev[:])
	testing.expect_value(t, perr, claphost.Error.Event_Invalid)

	nan_ev := [1]claphost.Event {
		claphost.Param_Event{sample_offset = 0, param_id = 1, value = math.nan_f64()},
	}
	_, perr = claphost.process(sep, 8, in_buf, out_buf, nan_ev[:])
	testing.expect_value(t, perr, claphost.Error.Event_Invalid)

	bad_note := [1]claphost.Event {
		claphost.Note_Event {
			sample_offset = 0,
			kind = .Note_On,
			note_id = -1,
			port_index = 0,
			channel = 0,
			key = 128,
			velocity = 0.5,
		},
	}
	_, perr = claphost.process(sep, 8, in_buf, out_buf, bad_note[:])
	testing.expect_value(t, perr, claphost.Error.Event_Invalid)
}
