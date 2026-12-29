package claphost_tests

import "../../src/audio"
import "../../src/files"
import "../../src/model"
import m "../../src/monitor"
import h "../../src/pluginhost"
import "../../src/session"
import "../../src/store"
import le "core:encoding/endian"
import "core:fmt"
import "core:mem"
import vm "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

@(private = "file")
value :: proc(i: int) -> int {return 8192 + 2 * (i % 397)}

@(private = "file")
song :: proc(t: ^testing.T, root: string, frames: int) -> []byte {
	if !testing.expect_value(t, store.create(root, "Listen"), "") {return nil}
	header := audio.header(m.RATE, 2, frames)
	data := make([]byte, len(header) + frames * 4)
	copy(data, header[:])
	for i in 0 ..< frames {
		v := value(i)
		le.unchecked_put_u16le(data[44 + i * 4:], u16(v))
		le.unchecked_put_u16le(data[46 + i * 4:], u16(-v / 2))
	}
	if !testing.expect(
		t,
		os.write_entire_file(fmt.aprintf("%s/assets/src.wav", root), data) == nil,
	) {return nil}
	state := session.create("Listen")
	state.project = {
		name        = "Listen",
		tempo_milli = 100000,
		meter       = {7, 8},
		tracks      = []model.Track{{id = "src", name = "Source"}},
		samples     = []model.Sample{{id = "src", name = "Pulse"}},
		patterns    = []model.Pattern{{"p", "Note", 1, {{"n", "src", 0, 60, 127, 0, ""}}, nil}},
		clips       = []model.Clip{{"c", "src", "p", 0, false}},
		effects     = []model.Effect{{id = "guard", kind = "limiter"}},
	}
	keep: store.Validated
	if !testing.expect_value(t, store.save(root, &state, keep = &keep), "") {return nil}
	return keep.manifest
}

// Master lookahead is 192 samples. The fixture changes timing on its
// first block in this 7/8 project, delaying by 301 with a 3-frame tail.
@(private = "file")
listen_direct :: proc(
	t: ^testing.T,
	root, kind, path, id: string,
	frames: int,
	preinsert := false,
) {
	state, err := store.load(root)
	if !testing.expect_value(t, err, "") {return}
	s, why := h.plan_listener(&state.project, root, "src", m.RATE, preinsert)
	if !testing.expect_value(t, why, "") {return}
	inst, issue := h.open(kind, path, id, live = true)
	if !testing.expect_value(t, issue, "") {return}
	defer h.close(inst)
	problem := h.prepare_listener(s, inst, m.BLOCK, {{1, 1}}, 1000)
	if !testing.expect_value(t, problem, "") {return}
	testing.expect_value(t, inst.latency, 301)
	if !testing.expect_value(t, s.frames, frames + 3) {return}
	for at, i := 0, 0; at < s.frames; i += 1 {
		if !testing.expect(t, i < 10 + frames / m.BLOCK) {return}
		block: [2][]f32
		{
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			block, problem = h.listen_block(s, nil, 0 if i % 2 == 0 else 1000)
		}
		if !testing.expect_value(t, problem, "") {return}
		for x, j in block[0] {
			want := f32(value(at)) / 32768 if at < frames else 0
			if !testing.expect(t, x == want && block[1][j] == -want / 2) {return}
			at += 1
		}
	}
}

@(private = "file")
Case :: enum {
	Play,
	Early,
	Cancel,
	Stale,
	Revision,
	Tempo,
	Fail,
	Bad_Read,
}

@(private = "file")
listen_child :: proc(
	t: ^testing.T,
	cli, root, expected, kind, path, id: string,
	frames: int,
	mode: Case,
	preinsert := false,
) {
	region, ok := m.create(128, 105000 if mode == .Tempo else 100000, {{1, 0.5}}, audition = true)
	if !testing.expect(t, ok) {return}
	defer m.close(&region)
	p := region.page
	if mode == .Cancel {p.stop = true}
	stale := mode == .Stale || mode == .Revision || mode == .Tempo
	// A non-module path proves all three checks happen before loading.
	module := expected if stale || mode == .Cancel else path
	args := []string {
		cli,
		"_listen_source" if preinsert else "_listen",
		m.name(&region),
		kind,
		module,
		id,
		root,
		"src",
		"1" if mode == .Revision else "0",
		expected,
		"",
	}
	command := args[:len(args) - 1]
	if mode == .Play && frames == 60 {
		// Recover the same gain from native state without initial controls.
		saved := fmt.aprintf("%s/%s-%s.sigstate", root, kind, "source" if preinsert else "track")
		inst, why := h.open(kind, path, id)
		if !testing.expect_value(t, why, "") {return}
		_, reason := h.save_state(inst, {{1, 0.5}}, saved)
		h.close(inst)
		if !testing.expect_value(t, reason, "") {return}
		p.initial_count = 0
		args[len(args) - 1] = saved
		command = args
	}
	child, err := os.process_start({command = command})
	if !testing.expect(t, err == nil) {return}
	done := false
	defer if !done {
		_ = os.process_kill(child)
		_, _ = os.process_wait(child, 2 * time.Second)
	}
	start := time.tick_now()
	total := frames + 3
	at, ramp, change := 0, -1, total
	stopped := false
	for {
		if !testing.expect(
			t,
			time.tick_since(start) < 8 * time.Second,
			"effect child timed out",
		) {return}
		sync.atomic_add(&p.heart, 1)
		if sync.atomic_load(&p.phase) == .Playing && !stopped {
			if !testing.expect_value(t, int(sync.atomic_load(&p.total)), total) ||
			   !testing.expect_value(t, sync.atomic_load(&p.latency), u32(301)) {return}
			head := int(sync.atomic_load(&p.write))
			if !testing.expect(t, head >= at && head <= total && head - at <= m.CAPACITY) {return}
			// Change controls only while the worker is parked at its lead.
			if head == total || head - at >= p.lead {
				if mode == .Bad_Read {
					sync.atomic_store(&p.read, u32(head + 1))
					stopped = true
				} else if mode == .Early {
					sync.atomic_store(&p.stop, true)
					stopped = true
				} else if at == 0 {
					sync.atomic_store(&p.wet, 0)
					ramp = head + 192
					testing.expect(t, m.send_control(p, {1, 0.3125 if mode == .Fail else 1}))
				} else if at > 1500 && sync.atomic_load(&p.wet) == 0 {
					sync.atomic_store(&p.wet, 1000)
				} else if at > 4000 && change == total {
					change = head + 192 + 301
					testing.expect(t, m.send_control(p, {1, 0.25}))
				}
				if !stopped {
					end := min(at + 193, head)
					for i in at ..< end {
						gain := 0.5 + 0.5 * clamp(f64(i + 1 - ramp) / 240, 0, 1)
						if i >= change {gain = 0.25}
						want := f32(f64(value(i)) / 32768 * gain) if i < frames else 0
						actual := p.samples[i & (m.CAPACITY - 1)]
						if !testing.expectf(
							t,
							actual == [2]f32{want, -want / 2},
							"%s[%d] got %v want %v",
							kind,
							i,
							actual,
							want,
						) {return}
					}
					at = end
					sync.atomic_store(&p.read, u32(at))
				}
			}
		}
		state, result := os.process_wait(child, 0)
		if result == .Timeout {time.sleep(time.Millisecond); continue}
		done = result == nil
		if !testing.expect(t, done) {return}
		if state.exit_code == 2 && sync.atomic_load(&p.progress) == 0 {
			testing.expectf(
				t,
				false,
				"Cannot attach audio worker %s (exit 2). Rebuild sig and check SIG_LISTEN_TEST_CLI for this checkout.",
				cli,
			)
			return
		}
		msg := strings.trim_right(string(p.error[:]), "\x00")
		if stale || mode == .Fail || mode == .Bad_Read {
			testing.expect(t, !state.success && p.phase == .Failed)
			if mode == .Bad_Read {
				testing.expect_value(t, msg, "Invalid effect stream position")
			} else if stale {
				testing.expect_value(t, msg, "Project changed. Reopen Plug-ins.")
			} else {
				testing.expect(t, strings.contains(msg, "plug-in failed to process"))
			}
		} else {
			testing.expectf(t, state.success && p.phase == .Stopped, "%s %v: %s", kind, mode, msg)
			testing.expect_value(t, at, total if mode == .Play else 0)
		}
		return
	}
}

@(test)
finite_effect_audition :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	cli, child := os.lookup_env("SIG_LISTEN_TEST_CLI", context.allocator)
	root, err := os.mkdir_temp("", "sig-listen-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(root)
	for frames in ([2]int{60, 24601}) {
		project := fmt.aprintf("%s/Song %d.sigproj", root, frames)
		data := song(t, project, frames)
		if len(data) == 0 {return}
		expected := fmt.aprintf("%s/base%d", root, frames)
		if !testing.expect(t, os.write_entire_file(expected, data) == nil) {return}
		old := fmt.aprintf("%s/old%d", root, frames)
		data[0] = 'x'
		if !testing.expect(t, os.write_entire_file(old, data) == nil) {return}
		for kind in ([2]string{"clap", "vst3"}) {
			fh, ok := acquire_fixture(t, kind)
			if !ok {return}
			defer release_fixture(&fh)
			id := "dev.sig.test.gain" if kind == "clap" else "BA43010174724D0EA6ED32719D412F71"
			for source in ([2]bool{false, true}) {
				listen_direct(t, project, kind, fh.path, id, frames, source)
				if !child {continue}
				listen_child(t, cli, project, expected, kind, fh.path, id, frames, .Play, source)
				if testing.failed(t) {return}
			}
			if !child || frames == 60 {continue}
			for mode in ([?]Case{.Early, .Cancel, .Revision, .Tempo, .Fail, .Bad_Read, .Stale}) {
				listen_child(
					t,
					cli,
					project,
					old if mode == .Stale else expected,
					kind,
					fh.path,
					id,
					frames,
					mode,
				)
				if testing.failed(t) {return}
			}
		}
	}
}

// Print the same 7/8 clock and dynamic delay as the audition. Six copies
// are hotter than full scale before the effect. Only the output may clip.
@(test)
preinsert_print :: proc(t: ^testing.T) {
	arena: vm.Arena
	defer vm.arena_destroy(&arena)
	context.allocator = vm.arena_allocator(&arena)
	dir, err := os.mkdir_temp("", "sig-print-*", context.allocator)
	if !testing.expect(t, err == nil) {return}
	defer os.remove_all(dir)
	for frames in ([2]int{60, 2087}) {
		root := fmt.aprintf("%s/Song %d.sigproj", dir, frames)
		if len(song(t, root, frames)) == 0 {return}
		s, why := store.load(root)
		if !testing.expect_value(t, why, "") {return}
		p := &s.project
		p.tracks[0].muted, p.tracks[0].pan = true, 0.5
		p.clips = make([]model.Clip, 6)
		for &c, i in p.clips {c = {fmt.aprintf("c%d", i), "src", "p", 0, false}}
		for kind in ([2]string{"clap", "vst3"}) {
			fh, ok := acquire_fixture(t, kind)
			if !ok {return}
			defer release_fixture(&fh)
			id := "dev.sig.test.gain" if kind == "clap" else "BA43010174724D0EA6ED32719D412F71"
			saved := fmt.aprintf("%s/%s.sigstate", root, kind)
			inst, issue := h.open(kind, fh.path, id)
			if !testing.expect_value(t, issue, "") {return}
			_, issue = h.save_state(inst, {{1, 0.5}}, saved)
			h.close(inst)
			if !testing.expect_value(t, issue, "") {return}
			snapshot, io_err := os.read_entire_file(saved, context.allocator)
			if !testing.expect(t, io_err == nil) {return}
			req := h.Request {
				format    = kind,
				path      = fh.path,
				id        = id,
				project   = p,
				root      = root,
				track     = "src",
				revision  = 29,
				output    = fmt.aprintf("%s/print.wav", dir),
				preinsert = true,
			}
			for copies in ([2]int{6, 3}) {
				if copies == 3 {req.state = snapshot}
				writer: files.Writer
				defer files.discard(&writer)
				report, problem := h.stage_bounce(req, &writer)
				if !testing.expect_value(t, problem, "") {return}
				testing.expect(
					t,
					report.ok &&
					report.tap == "pre-insert" &&
					report.track == "src" &&
					report.revision == 29,
				)
				testing.expect(
					t,
					report.id == id &&
					report.sample_rate == 48000 &&
					report.input_frames == frames,
				)
				testing.expect(
					t,
					report.latency_frames == 301 && report.tail_frames == 3 && !report.tail_capped,
				)
				testing.expect_value(t, report.rendered_frames, frames + 3)
				testing.expect_value(t, report.clipped_frames, frames if copies == 6 else 0)
				testing.expect_value(
					t,
					report.peak,
					f64(copies * value(min(frames - 1, 396))) / 32768,
				)
				testing.expect(t, !os.exists(req.output))
				data := make([]byte, 4 * (frames + 3))
				reader, _, readable := files.borrow_staged(&writer, 44 + len(data))
				if !testing.expect(t, readable) {return}
				_, issue = audio.frozen_wave_digest(&reader, frames + 3)
				if !testing.expect_value(t, issue, "") ||
				   !testing.expect(t, files.read_exact(&reader, 44, data)) {return}
				for i in 0 ..< frames + 3 {
					v := value(i) * copies if i < frames else 0
					left := i16(le.unchecked_get_u16le(data[4 * i:]))
					right := i16(le.unchecked_get_u16le(data[4 * i + 2:]))
					if !testing.expectf(
						t,
						left == i16(min(v, 32767)) && right == i16(-v / 2),
						"%s frame %d",
						kind,
						i,
					) {return}
				}
			}
			// At 100 BPM the 60-frame source can end exactly at ten
			// minutes. Discover the excess tail on the first block.
			if frames == 60 {
				late := p^
				late.clips = []model.Clip{{"end", "src", "p", 959998, false}}
				req.project = &late
				writer: files.Writer
				defer files.discard(&writer)
				_, problem := h.stage_bounce(req, &writer)
				testing.expect_value(t, problem, "render with tail exceeds 10 minutes")
				testing.expect(t, !os.exists(req.output))
			}
		}
	}
}

@(test)
preinsert_scope :: proc(t: ^testing.T) {
	p := model.Project {
		tracks = {{id = "src"}, {id = "bus"}},
	}
	req := h.Request {
		preinsert = true,
		project   = &p,
		track     = "src",
		output    = "invalid",
	}
	w: files.Writer
	defer files.discard(&w)
	for i in 0 ..< 7 {
		q := req
		switch i {
		case 0:
			q.project = nil
		case 1:
			q.track = ""
		case 2:
			q.rate = 44100
		case 3:
			q.in_mix = true
		case 4:
			q.lane = "m"
		case 5:
			q.freeze = true
		case 6:
			q.settings = []h.Setting{{1, 0.5}}
		}
		_, why := h.stage_bounce(q, &w)
		testing.expect_value(
			t,
			why,
			"a pre-insert print requires one 48 kHz project track without overrides",
		)
	}
	p.routes = []model.Route{{"bus", "src", 0, true}}
	_, why := h.stage_bounce(req, &w)
	testing.expect_value(t, why, "choose a source track without incoming routes")
}
