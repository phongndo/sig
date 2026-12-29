package convolution_tests

import "../../src/dsp"
import "core:fmt"
import "core:math"
import "core:mem"
import vm "core:mem/virtual"
import "core:testing"

@(private = "file")
room_rand :: proc(seed: ^u32) -> f32 {
	x := seed^
	x ~= x << 13
	x ~= x >> 17
	x ~= x << 5
	seed^ = x
	return f32(f64(x) / 2147483648.0 - 1.0)
}

@(private = "file")
room_energy :: proc(slice: [][2]f32) -> (el, er: f64) {
	for s in slice {
		el += f64(s.x) * f64(s.x)
		er += f64(s.y) * f64(s.y)
	}
	return
}

@(private = "file")
room_hf_ratio :: proc(slice: [][2]f32) -> f64 {
	if len(slice) < 2 {return 0}
	diff_e, tot_e := 0.0, 0.0
	for i in 1 ..< len(slice) {
		dl := f64(slice[i].x - slice[i - 1].x)
		dr := f64(slice[i].y - slice[i - 1].y)
		diff_e += dl * dl + dr * dr
		tot_e += f64(slice[i].x) * f64(slice[i].x) + f64(slice[i].y) * f64(slice[i].y)
	}
	return diff_e / tot_e if tot_e > 0 else 0
}

@(test)
room_validation_and_determinism_across_rates :: proc(t: ^testing.T) {
	_, err := dsp.room_ir(48000, "")
	testing.expect(t, err != "")
	_, err = dsp.room_ir(48000, "cathedral")
	testing.expect(t, err != "")
	_, err = dsp.room_ir(7999, "studio")
	testing.expect(t, err != "")
	_, err = dsp.room_ir(192001, "hall")
	testing.expect(t, err != "")

	rooms := [3]string{"studio", "hall", "plate"}
	rates := [5]int{8000, 44100, 48000, 96000, 192000}
	for room in rooms {
		for rate in rates {
			a: vm.Arena
			defer vm.arena_destroy(&a)
			context.allocator = vm.arena_allocator(&a)

			ir1, err1 := dsp.room_ir(rate, room)
			ir2, err2 := dsp.room_ir(rate, room)
			if !testing.expect(t, err1 == "" && err2 == "", err1) {return}
			testing.expect(t, len(ir1) > 0 && len(ir1) <= dsp.CONVOLVER_MAX_IR)
			testing.expect_value(t, len(ir1), len(ir2))
			// Strict bit-for-bit determinism.
			for i in 0 ..< len(ir1) {
				testing.expect(t, ir1[i] == ir2[i])
			}
		}
	}

	// Verify 192 kHz rooms clamp <= CONVOLVER_MAX_IR and compile directly in convolver_init.
	for room in rooms {
		a: vm.Arena
		defer vm.arena_destroy(&a)
		context.allocator = vm.arena_allocator(&a)
		ir, rerr := dsp.room_ir(192000, room)
		if !testing.expect(t, rerr == "" && len(ir) <= dsp.CONVOLVER_MAX_IR, rerr) {return}
		k, st, cerr := dsp.convolver_init(ir, 0, context.allocator)
		testing.expect(t, cerr == "" && k != nil && st != nil, cerr)
	}
}

@(test)
room_stereo_dc_finite_tail_and_bandwidth :: proc(t: ^testing.T) {
	rate :: 48000
	a: vm.Arena
	defer vm.arena_destroy(&a)
	context.allocator = vm.arena_allocator(&a)

	studio, s_err := dsp.room_ir(rate, "studio")
	hall, h_err := dsp.room_ir(rate, "hall")
	plate, p_err := dsp.room_ir(rate, "plate")
	if !testing.expect(t, s_err == "" && h_err == "" && p_err == "") {return}

	// Expected approximate durations: studio ~0.65s, plate ~1.2s, hall ~2.0s.
	testing.expect(t, len(studio) < len(plate) && len(plate) < len(hall))
	testing.expect(t, abs(len(hall) - 2 * rate) <= 100)
	testing.expect(t, abs(len(plate) - int(1.2 * f64(rate))) <= 100)

	named := [3]struct {
		name: string,
		ir:   [][2]f32,
	}{{"studio", studio}, {"hall", hall}, {"plate", plate}}

	for item in named {
		ir := item.ir
		// Strictly no dry tap at frame 0, clean zero endpoint.
		testing.expect(t, ir[0] == [2]f32{}, item.name)
		testing.expect(t, ir[len(ir) - 1] == [2]f32{}, item.name)

		// Finite, zero DC, no clipping peak, balanced stereo, low L/R correlation.
		sum_l, sum_r, el, er, cross := 0.0, 0.0, 0.0, 0.0, 0.0
		peak := f32(0)
		for s in ir {
			testing.expect(t, !math.is_nan(s.x) && !math.is_inf(s.x))
			testing.expect(t, !math.is_nan(s.y) && !math.is_inf(s.y))
			peak = max(peak, abs(s.x), abs(s.y))
			sum_l += f64(s.x)
			sum_r += f64(s.y)
			el += f64(s.x) * f64(s.x)
			er += f64(s.y) * f64(s.y)
			cross += f64(s.x) * f64(s.y)
		}
		mean_l := abs(sum_l) / f64(len(ir))
		mean_r := abs(sum_r) / f64(len(ir))
		testing.expect(
			t,
			mean_l < 1e-5 && mean_r < 1e-5,
			fmt.tprintf("%s DC %g %g", item.name, mean_l, mean_r),
		)
		testing.expect(t, peak > 0.01 && peak < 0.6, fmt.tprintf("%s peak %g", item.name, peak))

		l2 := math.sqrt(0.5 * (el + er))
		testing.expect(t, l2 > 0.7 && l2 < 1.3, fmt.tprintf("%s l2 %g", item.name, l2))

		ratio := math.sqrt(el / er)
		testing.expect(
			t,
			ratio > 0.85 && ratio < 1.18,
			fmt.tprintf("%s L/R ratio %g", item.name, ratio),
		)

		corr := abs(cross) / math.sqrt(el * er)
		testing.expect(t, corr < 0.25, fmt.tprintf("%s stereo corr %g", item.name, corr))

		// Monotonic tail decay across thirds; final 20 ms much quieter than first third.
		n3 := len(ir) / 3
		e1_l, e1_r := room_energy(ir[:n3])
		e2_l, e2_r := room_energy(ir[n3:2 * n3])
		e3_l, e3_r := room_energy(ir[2 * n3:])
		e1, e2, e3 := e1_l + e1_r, e2_l + e2_r, e3_l + e3_r
		testing.expect(
			t,
			e1 > e2 && e2 > e3 && e3 > 0,
			fmt.tprintf("%s decay %g %g %g", item.name, e1, e2, e3),
		)
		end_l, end_r := room_energy(ir[len(ir) - rate / 50:])
		testing.expect(t, (end_l + end_r) < e1 * 0.01, item.name)
	}

	// Pre-delay ordering: hall (~18 ms) has silent prefix longer than studio (~4 ms) and plate (~2 ms).
	first_nz :: proc(ir: [][2]f32) -> int {
		for s, i in ir {if abs(s.x) > 1e-6 || abs(s.y) > 1e-6 {return i}}
		return len(ir)
	}
	testing.expect(t, first_nz(plate) < first_nz(studio) && first_nz(studio) < first_nz(hall))
	testing.expect(t, first_nz(hall) >= 15 * rate / 1000)

	// Bandwidth: plate is brighter than hall; hall's late tail is darker than its early region.
	hf_plate := room_hf_ratio(plate)
	hf_hall := room_hf_ratio(hall)
	testing.expect(
		t,
		hf_plate > hf_hall * 1.15,
		fmt.tprintf("plate hf %g vs hall %g", hf_plate, hf_hall),
	)

	hall_early_hf := room_hf_ratio(hall[first_nz(hall):first_nz(hall) + rate / 5])
	hall_late_hf := room_hf_ratio(hall[rate:rate + rate / 2])
	testing.expect(
		t,
		hall_late_hf < hall_early_hf,
		fmt.tprintf("hall early %g vs late %g", hall_early_hf, hall_late_hf),
	)
}

@(test)
room_wet_energy_and_no_per_frame_alloc :: proc(t: ^testing.T) {
	rate :: 48000

	// Check setup-only allocation behavior: caller allocator gets exactly 1 slice allocation.
	track: mem.Tracking_Allocator
	mem.tracking_allocator_init(&track, context.allocator)
	defer mem.tracking_allocator_destroy(&track)
	prev := context.allocator
	context.allocator = mem.tracking_allocator(&track)
	ir, rerr := dsp.room_ir(rate, "hall")
	context.allocator = prev
	defer delete(ir, mem.tracking_allocator(&track))
	if !testing.expect(t, rerr == "", rerr) {return}
	testing.expect_value(t, track.total_allocation_count, 1)

	// Measure wet/dry balance at 25% wet across all rooms through the Sig convolver.
	a: vm.Arena
	defer vm.arena_destroy(&a)
	alloc := vm.arena_allocator(&a)

	seed: u32 = 0x9876_5432
	dry := make([][2]f32, rate, alloc)
	for i in 0 ..< len(dry) {
		dry[i] = {room_rand(&seed) * 0.2, room_rand(&seed) * 0.2}
	}
	dry_el, dry_er := room_energy(dry)
	dry_rms := math.sqrt(0.5 * (dry_el + dry_er) / f64(len(dry)))

	for room in ([3]string{"studio", "hall", "plate"}) {
		rir, err := dsp.room_ir(rate, room)
		if !testing.expect(t, err == "", err) {return}
		defer delete(rir)
		k, st, cerr := dsp.convolver_init(rir, 0, alloc)
		if !testing.expect(t, cerr == "", cerr) {return}

		// Pure wet (wet=1.0) scaled by 0.25 vs dry scaled by 0.75 (exact 25% wet insert balance).
		wet_buf := make([][2]f32, len(dry), alloc)
		copy(wet_buf, dry)
		dsp.convolver_process(k, st, wet_buf, dsp.Convolver_Params{wet = 1.0, gain = 1.0})
		wet_el, wet_er := room_energy(wet_buf)
		wet_rms := math.sqrt(0.5 * (wet_el + wet_er) / f64(len(wet_buf)))

		// At 25% wet: (0.25 * wet_rms) / (0.75 * dry_rms) should sit naturally around -14..-5 dB.
		ratio_db := 20.0 * math.log10((0.25 * wet_rms) / (0.75 * dry_rms))
		testing.expect(
			t,
			ratio_db > -14.0 && ratio_db < -5.0,
			fmt.tprintf("%s 25%% wet/dry = %.2f dB", room, ratio_db),
		)

		// Full 25% wet insert mix stays finite and well below clipping.
		mix_buf := make([][2]f32, len(dry), alloc)
		copy(mix_buf, dry)
		dsp.convolver_reset(st)
		dsp.convolver_process(k, st, mix_buf, dsp.Convolver_Params{wet = 0.25, gain = 1.0})
		for s in mix_buf {
			testing.expect(t, abs(s.x) < 1.0 && abs(s.y) < 1.0)
		}
	}
}
