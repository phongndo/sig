package audio

import "../files"
import "../model"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import vm "core:mem/virtual"
import "core:slice"
import "core:strings"

MAX_STEM_TRACKS :: METER_TRACKS
MAX_STEM_SECONDS :: 600
MAX_STEM_BYTES :: i64(2) << 30 // 2 GiB total WAV output cap across all stems
STEM_MANIFEST :: "manifest.json"

Stem_Tap :: enum {
	Source,
	Pre_Master,
}

Stem_Feed :: struct {
	track, name, file: string,
	peak, rms:         f64,
	clipped_frames:    int,
}

Stem_Omission :: struct {
	track, reason: string,
	destination:   string `json:",omitempty"`,
}

Stem_Manifest :: struct {
	version, revision:                 int,
	tap:                               string,
	tracks, frames, rate:              int,
	start_tick, end_tick, start_frame: int,
	sum_peak, sum_rms:                 f64,
	sum_clipped_frames:                int,
	files:                             []string,
	feeds:                             []Stem_Feed,
	omitted:                           []Stem_Omission,
}

Stem_Report :: struct {
	tracks, frames, rate: int,
	// Only for Pre_Master. Allocated in the request arena, borrows project IDs and names.
	manifest:             ^Stem_Manifest,
}

// Bypass Master on a private copy before computing tails and latency.
// Track and bus lookahead still needs its full compensation.
@(private)
pre_master_view :: proc(p: ^model.Project) -> (model.Project, string) {
	if why := model.validate_effects(p.tracks, p.samples, p.effects); why != "" {return {}, why}
	view := p^
	view.effects = slice.clone(p.effects)
	for &fx in view.effects {
		if fx.track == "" {fx.bypassed = true}
	}
	return view, ""
}

// Render one stereo 16-bit WAV stem per source or master feed into a newly created
// output directory. All stems share one compiled plan, preserving voice order,
// gain, pan, mute/solo/clip-mute state, and exact common frame count (full mix
// including tails when start_tick == 0 && end_tick == 0, or exact [start_tick,
// end_tick) otherwise) with no normalization.
stems :: proc(
	p: ^model.Project,
	root, output: string,
	rate: int,
	start_tick: int = 0,
	end_tick: int = 0,
	directory: files.Directory = files.INVALID,
	tap: Stem_Tap = .Source,
	revision := 0,
) -> (
	Stem_Report,
	string,
) {
	if p == nil {
		return {}, "project is nil"
	}
	parent, leaf, path_ok := split_stem_dir(output)
	if !path_ok || directory != files.INVALID && output != leaf {
		return {}, "invalid stem output directory"
	}
	if len(p.tracks) == 0 {
		return {}, "project has no tracks"
	}
	if len(p.tracks) > MAX_STEM_TRACKS {
		return {}, "too many tracks"
	}

	caller_alloc := context.allocator
	scratch: vm.Arena
	defer vm.arena_destroy(&scratch)
	temp := vm.arena_allocator(&scratch)

	// Validate stable, unique track IDs before compilation or disk mutation.
	seen := make(map[string]bool, len(p.tracks), temp)
	for track in p.tracks {
		if !model.valid_id(track.id) || track.id in seen {
			return {}, "invalid or duplicate track ID"
		}
		seen[track.id] = true
	}

	// Compile the full mix plan once in scratch memory so assets are loaded
	// once and freed before return.
	plan: ^Plan
	err: string
	{
		context.allocator = temp
		view := p^
		if tap == .Pre_Master {
			view, err = pre_master_view(p)
			if err != "" {return {}, err}
		}
		plan, err = compile(&view, root, rate)
	}
	if err != "" {
		return {}, strings.clone(err, caller_alloc)
	}

	// Determine common frame window and enforce explicit preflight caps.
	start, frames, range_err := offline_window(plan, start_tick, end_tick)
	if range_err != "" {return {}, range_err}
	if frames > rate * MAX_STEM_SECONDS {
		return {}, "stem render exceeds 10 minutes"
	}
	wav_bytes := i64(44) + i64(frames) * 4
	if wav_bytes - 8 > i64(max(u32)) {
		return {}, "stem WAV exceeds 32-bit RIFF limit"
	}
	count := len(p.tracks)
	direct := plan.source_audible
	if tap == .Pre_Master {
		if plan.routing != nil {direct = plan.routing.to_master}
		count = 0
		for active in direct[:plan.tracks] {if active {count += 1}}
	}
	if i64(count) * wav_bytes > MAX_STEM_BYTES {
		return {}, "stem render exceeds 2 GiB total output limit"
	}

	// The pre-master graph runs once. Source isolation reuses this allocation,
	// resetting all processors to a cold start at each source boundary.
	seed, state_err := prepare_cursor(plan, temp)
	if state_err != "" {return {}, strings.clone(state_err, caller_alloc)}

	// Open parent without following symlinks, atomically create the new output
	// directory, and hold one stable directory descriptor for all writes.
	parent_fd := directory
	if parent_fd == files.INVALID {
		parent_err: string
		parent_fd, parent_err = files.open_dir(parent)
		if parent_err != "" {return {}, parent_err}
	}
	defer if directory == files.INVALID {files.close(parent_fd)}

	if create_err := files.create_child(parent_fd, leaf); create_err != "" {
		return {}, create_err
	}

	stem_dir := files.directory_child(parent_fd, leaf)
	if stem_dir == files.INVALID {
		files.remove_empty_child(parent_fd, leaf)
		return {}, "cannot open created output directory"
	}

	committed := make([dynamic]string, 0, len(p.tracks), temp)
	succeeded := false
	defer {
		if !succeeded {
			// Remove only the exact leaves we published into our stable
			// directory, then rmdir only if empty. Never recurse or follow links.
			for name in committed {
				files.remove_leaf(stem_dir, name)
			}
			files.close(stem_dir)
			files.remove_empty_child(parent_fd, leaf)
		} else {
			files.close(stem_dir)
		}
	}

	if tap == .Pre_Master {
		manifest := Stem_Manifest {
			version     = 1,
			revision    = revision,
			tap         = "pre-master",
			tracks      = count,
			frames      = frames,
			rate        = rate,
			start_tick  = start_tick,
			end_tick    = end_tick,
			start_frame = start,
			files       = make([]string, count, temp),
			feeds       = make([]Stem_Feed, count, temp),
			omitted     = make([]Stem_Omission, len(p.tracks) - count, temp),
		}
		{
			context.allocator = temp
			if why := write_feeds(
				p,
				plan,
				seed,
				direct[:plan.tracks],
				&manifest,
				stem_dir,
				&committed,
			); why != "" {
				return {}, strings.clone(why, caller_alloc)
			}
		}
		files.sync_dir(parent_fd)
		succeeded = true
		// Only the successful result escapes the render scratch arena.
		saved := new(Stem_Manifest)
		saved^ = manifest
		saved.files = slice.clone(manifest.files)
		saved.feeds = slice.clone(manifest.feeds)
		saved.omitted = slice.clone(manifest.omitted)
		for &file, i in saved.files {
			file = strings.clone(file)
			saved.feeds[i].file = file
		}
		return Stem_Report{tracks = count, frames = frames, rate = rate, manifest = saved}, ""
	}

	// Size one reusable event buffer for isolating each track from the single plan.
	track_counts := make([]int, len(p.tracks), temp)
	for lane in plan.lanes[:plan.voices] {
		for e in lane {
			track_counts[e.track] += 1
		}
	}
	max_track_events := 0
	for c in track_counts {
		max_track_events = max(max_track_events, c)
	}
	scratch_events := make([]Event, max_track_events, temp)

	for track, ti in p.tracks {
		isolated := Plan {
			rate         = plan.rate,
			tempo_milli  = plan.tempo_milli,
			tempo_points = plan.tempo_points,
			tempo_id     = plan.tempo_id,
			meter_points = plan.meter_points,
			meter_id     = plan.meter_id,
			beat_ticks   = plan.beat_ticks,
			bar_ticks    = plan.bar_ticks,
			frames       = plan.frames,
			length       = plan.length,
			tracks       = plan.tracks,
			balances     = plan.balances,
			routing      = plan.routing,
			inserts      = plan.inserts,
			latency      = plan.latency,
		}
		if track_counts[ti] > 0 {
			cursor := 0
			voices := 0
			for lane in plan.lanes[:plan.voices] {
				lane_start := cursor
				for e in lane {
					if e.track == ti {
						scratch_events[cursor] = e
						cursor += 1
					}
				}
				if cursor > lane_start {
					isolated.lanes[voices] = scratch_events[lane_start:cursor]
					voices += 1
				}
			}
			isolated.voices = voices
		}

		name := fmt.aprintf("%s.wav", track.id, allocator = temp)
		if write_err := write_stem(&isolated, seed, start, frames, stem_dir, name);
		   write_err != "" {
			return {}, write_err
		}
		append(&committed, name)
	}

	files.sync_dir(parent_fd)
	succeeded = true
	return Stem_Report{tracks = len(p.tracks), frames = frames, rate = rate}, ""
}

@(private = "file")
omission :: proc(p: ^model.Project, track: model.Track) -> Stem_Omission {
	if track.muted {return {track.id, "muted", ""}}
	for route in p.routes {
		if !route.send && route.source == track.id {
			return {track.id, "routed", route.destination}
		}
	}
	return {track.id, "solo-excluded", ""}
}

// Read each post-fader tile before the next process call reuses the meter
// buffers. A shared graph is essential for inserts on buses fed by several
// tracks (e.g. a compressor's detector must see their sum).
@(private = "file")
write_feeds :: proc(
	p: ^model.Project,
	plan: ^Plan,
	seed: Cursor,
	direct: []bool,
	m: ^Stem_Manifest,
	dir: files.Directory,
	committed: ^[dynamic]string,
) -> string {
	BLOCK :: 1024
	Stream :: struct {
		track:  int,
		writer: files.Writer,
		stats:  Stats,
		power:  f64,
		pcm:    [BLOCK * 4]byte,
	}
	streams := make([]Stream, m.tracks)
	defer {
		for &s in streams {files.discard(&s.writer)}
	}
	h := header(m.rate, 2, m.frames)
	next := 0
	for track, i in p.tracks {
		if !direct[i] {
			m.omitted[i - next] = omission(p, track)
			continue
		}
		s := &streams[next]
		s.track = i
		name := fmt.aprintf("%s.wav", track.id)
		m.files[next] = name
		m.feeds[next] = {
			track = track.id,
			name  = track.name,
			file  = name,
		}
		err: string
		s.writer, err = files.begin(name, dir)
		if err != "" {return err}
		if !files.write(&s.writer, h[:]) {return "cannot write WAV header"}
		next += 1
	}

	cursor := seed
	buffer: [BLOCK][2]f32
	levels := new(Levels)
	mix: Stats
	mix_power: f64
	offline_seek(plan, &cursor, m.start_frame, buffer[:])
	for at := 0; at < m.frames && m.tracks > 0; {
		n := min(BLOCK, m.frames - at)
		for offset := 0; offset < n; offset += TILE {
			size := min(TILE, n - offset)
			// Dormant tracks need not touch their tile during playback.
			for &s in streams {levels.buses[s.track] = {}}
			process_metered(plan, &cursor, buffer[:size], false, levels)
			measure_pcm16(buffer[:size], &mix, &mix_power, nil)
			for &s in streams {
				// Meter tiles precede fan-out. Only a feed entering Master
				// includes its independent primary output trim.
				tile := levels.buses[s.track][:size]
				if plan.routing != nil && plan.routing.master_gain[s.track] != 1 {
					for &sample in tile {sample *= plan.routing.master_gain[s.track]}
				}
				measure_pcm16(tile, &s.stats, &s.power, s.pcm[offset * 4:(offset + size) * 4])
			}
		}
		for &s in streams {
			if !files.write(&s.writer, s.pcm[:n * 4]) {return "cannot write WAV samples"}
		}
		at += n
	}
	m.sum_peak = mix.peak
	m.sum_rms = math.sqrt(mix_power / (2 * f64(m.frames)))
	m.sum_clipped_frames = mix.clipped_frames
	for &s, i in streams {
		feed := &m.feeds[i]
		feed.peak = s.stats.peak
		feed.rms = math.sqrt(s.power / (2 * f64(m.frames)))
		feed.clipped_frames = s.stats.clipped_frames
	}
	// Finish every file and serialize the manifest before publishing the
	// first WAV. Publish the manifest last as a completion marker.
	data, encode_err := json.marshal(m^)
	if encode_err != nil {return "cannot encode stem manifest"}
	for &s, i in streams {
		if why := files.commit(&s.writer, false); why != "" {return why}
		append(committed, m.files[i])
	}
	return files.publish_leaf(dir, STEM_MANIFEST, data)
}

@(private = "file")
write_stem :: proc(
	plan: ^Plan,
	seed: Cursor,
	start, frames: int,
	dir: files.Directory,
	name: string,
) -> string {
	file, open_err := files.begin(name, dir)
	if open_err != "" {return open_err}
	defer files.discard(&file)
	if _, write_err := stream(plan, seed, start, frames, &file); write_err != "" {
		return write_err
	}
	return files.commit(&file, false)
}

split_stem_dir :: proc(
	path: string,
	windows_paths := ODIN_OS == .Windows,
) -> (
	parent, leaf: string,
	ok: bool,
) {
	if path == "" || strings.contains(path, "\x00") {
		return "", "", false
	}
	root_len, extended, root_ok := path_root_len(path, windows_paths)
	if !root_ok {
		return "", "", false
	}
	if extended && strings.index_byte(path, '/') >= 0 {
		return "", "", false
	}
	s := path
	for len(s) > root_len && is_path_sep(s[len(s) - 1], windows_paths) {
		s = s[:len(s) - 1]
	}
	if len(s) <= root_len {
		return "", "", false
	}
	if windows_paths && strings.index_byte(s[root_len:], ':') >= 0 {
		return "", "", false
	}

	rel := s[root_len:]
	sep := -1
	for i := len(rel) - 1; i >= 0; i -= 1 {
		if is_path_sep(rel[i], windows_paths) {
			sep = i
			break
		}
	}
	if sep < 0 {
		if root_len == 0 {
			parent = "."
			leaf = s
		} else {
			parent = s[:root_len]
			leaf = rel
		}
	} else {
		p := s[:root_len + sep]
		for len(p) > root_len && is_path_sep(p[len(p) - 1], windows_paths) {
			p = p[:len(p) - 1]
		}
		parent = p
		leaf = rel[sep + 1:]
	}
	if leaf == "" || leaf == "." || leaf == ".." || strings.contains_any(leaf, "/\\\x00") {
		return "", "", false
	}
	return parent, leaf, true
}

@(private = "file")
path_root_len :: proc(
	s: string,
	windows_paths: bool,
) -> (
	root_len: int,
	extended: bool,
	ok: bool,
) {
	if !windows_paths {
		if len(s) > 0 && s[0] == '/' {
			return 1, false, true
		}
		return 0, false, true
	}

	// Extended-length and Win32 device prefixes: \\?\... and \\.\...
	if len(s) >= 4 &&
	   s[0] == '\\' &&
	   s[1] == '\\' &&
	   (s[2] == '?' || s[2] == '.') &&
	   s[3] == '\\' {
		if s[2] == '.' {
			return 0, false, false
		}
		if len(s) >= 7 && is_ascii_alpha(s[4]) && s[5] == ':' && s[6] == '\\' {
			return 7, true, true
		}
		if len(s) >= 8 &&
		   (s[4] == 'U' || s[4] == 'u') &&
		   (s[5] == 'N' || s[5] == 'n') &&
		   (s[6] == 'C' || s[6] == 'c') &&
		   s[7] == '\\' {
			server_end := strings.index_byte(s[8:], '\\')
			if server_end <= 0 {
				return 0, false, false
			}
			server := s[8:8 + server_end]
			if server == "." || server == ".." || strings.contains_any(server, "/:") {
				return 0, false, false
			}
			share_start := 8 + server_end + 1
			share_end := strings.index_byte(s[share_start:], '\\')
			if share_end <= 0 {
				return 0, false, false
			}
			share := s[share_start:share_start + share_end]
			if share == "." || share == ".." || strings.contains_any(share, "/:") {
				return 0, false, false
			}
			return share_start + share_end + 1, true, true
		}
		return 0, false, false
	}

	// UNC paths: \\server\share\... or //server/share/...
	if len(s) >= 2 && is_path_sep(s[0], true) && is_path_sep(s[1], true) {
		server_end := index_path_sep(s[2:], true)
		if server_end <= 0 {
			return 0, false, false
		}
		server := s[2:2 + server_end]
		if server == "." ||
		   server == ".." ||
		   server == "?" ||
		   strings.index_byte(server, ':') >= 0 {
			return 0, false, false
		}
		share_start := 2 + server_end + 1
		share_end := index_path_sep(s[share_start:], true)
		if share_end <= 0 {
			return 0, false, false
		}
		share := s[share_start:share_start + share_end]
		if share == "." || share == ".." || strings.index_byte(share, ':') >= 0 {
			return 0, false, false
		}
		return share_start + share_end + 1, false, true
	}

	// Drive-letter absolute paths: C:\... or C:/... (reject drive-relative C:foo).
	if len(s) >= 2 && is_ascii_alpha(s[0]) && s[1] == ':' {
		if len(s) < 3 || !is_path_sep(s[2], true) {
			return 0, false, false
		}
		return 3, false, true
	}

	// Current-drive root-relative paths: \... or /...
	if len(s) >= 1 && is_path_sep(s[0], true) {
		return 1, false, true
	}

	return 0, false, true
}

@(private = "file")
is_path_sep :: proc(c: byte, windows_paths: bool) -> bool {
	return c == '/' || (windows_paths && c == '\\')
}

@(private = "file")
index_path_sep :: proc(s: string, windows_paths: bool) -> int {
	for i := 0; i < len(s); i += 1 {
		if is_path_sep(s[i], windows_paths) {
			return i
		}
	}
	return -1
}

@(private = "file")
is_ascii_alpha :: proc(c: byte) -> bool {
	return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z')
}
