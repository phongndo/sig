package audio

import "../files"
import "../model"
import le "core:encoding/endian"
import "core:math"
import vm "core:mem/virtual"
import "core:strings"
import "core:sync"

Stats :: struct {
	rate, frames:   int,
	peak, rms:      f64, // Linear amplitude on the float bus, before PCM16 conversion.
	clipped_frames: int,
}

// Optional synchronous tap for offline analysis. Frames are read-only and
// borrowed for one call. Effect preroll is outside the measured interval.
Offline_Tap :: struct {
	data:    rawptr,
	consume: proc(data: rawptr, frames: [][2]f32),
	stop:    ^bool, // Optional cancellation flag, written and observed atomically.
}

// Empty output selects analysis only. The same float bus feeds the meter and
// PCM encoder. A full render never silently truncates an arrangement; explicit
// tick ranges [start_tick, end_tick) stop at the requested end without tails.
render :: proc(
	p: ^model.Project,
	root, output: string,
	rate: int,
	dir: files.Directory = files.INVALID,
	start_tick: int = 0,
	end_tick: int = 0,
	listen := Listen{},
	tap := Offline_Tap{},
) -> (
	Stats,
	string,
) {
	return render_internal(p, root, output, rate, 0, dir, start_tick, end_tick, listen, tap)
}

preview :: proc(
	p: ^model.Project,
	root, output: string,
	rate, max_frames: int,
	dir: files.Directory = files.INVALID,
	start_tick: int = 0,
	end_tick: int = 0,
	listen := Listen{},
) -> (
	Stats,
	string,
) {
	if max_frames <= 0 {
		return {}, "preview frame limit must be positive"
	}
	return render_internal(p, root, output, rate, max_frames, dir, start_tick, end_tick, listen)
}

// A random seek restores active voices but discards effect history. Bound
// the additional DSP work before creating any output, including stem folders.
@(private)
offline_window :: proc(
	plan: ^Plan,
	start_tick, end_tick: int,
) -> (
	start, frames: int,
	err: string,
) {
	if start_tick == 0 && end_tick == 0 {
		if plan.frames <= 0 {return 0, 0, "empty arrangement"}
		return 0, plan.frames, ""
	}
	r, why := region(plan, start_tick, end_tick)
	if why != "" {return 0, 0, why}
	if plan.inserts != nil && plan.voices > 0 && r.start > plan.rate * 600 {
		return 0, 0, "offline effect preroll exceeds 10 minutes"
	}
	return r.start, r.end - r.start, ""
}

@(private)
render_internal :: proc(
	p: ^model.Project,
	root, output: string,
	rate, max_frames: int,
	dir: files.Directory = files.INVALID,
	start_tick: int = 0,
	end_tick: int = 0,
	listen := Listen{},
	tap := Offline_Tap{},
) -> (
	Stats,
	string,
) {
	// The caller may render several passes in one request. Retire each
	// pass's entire decoded sample set as soon as streaming finishes.
	state: vm.Arena
	defer vm.arena_destroy(&state)
	plan: ^Plan
	err: string
	{
		context.allocator = vm.arena_allocator(&state)
		plan, err = compile(p, root, rate, listen)
	}
	if err != "" {return {}, strings.clone(err)}
	start, frames, range_err := offline_window(plan, start_tick, end_tick)
	if range_err != "" {return {}, range_err}
	if max_frames > 0 {frames = min(frames, max_frames)}
	if frames > rate * 600 {return {}, "offline render exceeds 10 minutes"}
	seed, cursor_err := prepare_cursor(plan, vm.arena_allocator(&state))
	if cursor_err != "" {return {}, cursor_err}
	if output == "" {return stream(plan, seed, start, frames, nil, tap)}
	file, open_err := files.begin(output, dir)
	if open_err != "" {return {}, open_err}
	defer files.discard(&file)
	stats, write_err := stream(plan, seed, start, frames, &file, tap)
	if write_err != "" {return {}, write_err}
	if why := files.commit(&file); why != "" {return {}, why}
	return stats, ""
}

@(private)
stream :: proc(
	plan: ^Plan,
	seed: Cursor,
	start, frames: int,
	file: ^files.Writer,
	tap := Offline_Tap{},
) -> (
	Stats,
	string,
) {
	stats := Stats {
		rate   = plan.rate,
		frames = frames,
	}
	if file != nil {
		h := header(plan.rate, 2, frames)
		if !files.write(file, h[:]) {return {}, "cannot write WAV header"}
	}
	cursor := seed
	buffer: [1024][2]f32
	if !offline_seek(plan, &cursor, start, buffer[:], tap.stop) {return {}, "analysis cancelled"}
	pcm: [len(buffer) * 4]byte
	power: f64
	for at := 0; at < frames; {
		if tap.stop != nil && sync.atomic_load(tap.stop) {return {}, "analysis cancelled"}
		n := min(len(buffer), frames - at)
		if plan.voices > 0 {process(plan, &cursor, buffer[:n], false)}
		measure_pcm16(buffer[:n], &stats, &power, pcm[:n * 4] if file != nil else nil)
		if tap.consume != nil {tap.consume(tap.data, buffer[:n])}
		if file != nil && !files.write(file, pcm[:n * 4]) {return {}, "cannot write WAV samples"}
		at += n
	}
	if tap.stop != nil && sync.atomic_load(tap.stop) {return {}, "analysis cancelled"}
	stats.rms = math.sqrt(power / (2 * f64(frames)))
	return stats, ""
}

@(private)
offline_seek :: proc(
	plan: ^Plan,
	cursor: ^Cursor,
	start: int,
	buffer: [][2]f32,
	stop: ^bool = nil,
) -> bool {
	if start > 0 && plan.inserts != nil && plan.voices > 0 {
		// Advance the same cursor as a full render. Ignore preroll samples
		// in both the PCM writer and the meter. The limiter still reads
		// ahead of the requested end as it would during uninterrupted play.
		seek(plan, cursor, 0)
		for remaining := start; remaining > 0; {
			if stop != nil && sync.atomic_load(stop) {return false}
			n := min(remaining, len(buffer))
			process(plan, cursor, buffer[:n], false)
			remaining -= n
		}
	} else {
		seek(plan, cursor, start)
	}
	return true
}

@(private)
measure_pcm16 :: proc(buffer: [][2]f32, stats: ^Stats, power: ^f64, pcm: []byte) {
	for frame, i in buffer {
		clipped := false
		for value, ch in frame {
			x := f64(value)
			stats.peak = max(stats.peak, abs(x))
			power^ += x * x
			clipped = clipped || abs(x) > 1
			if pcm != nil {
				q := i16(clamp(math.round(x * 32768), -32768.0, 32767.0))
				le.unchecked_put_u16le(pcm[i * 4 + ch * 2:], u16(q))
			}
		}
		if clipped {stats.clipped_frames += 1}
	}
}
