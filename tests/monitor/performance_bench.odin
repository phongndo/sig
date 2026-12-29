package test_monitor

import m "../../src/monitor"
import "core:fmt"
import "core:mem"
import "core:slice"
import "core:testing"
import "core:time"

// Exclude setup, host, device and disk. Time publication separately.
// Each timing sample drains the complete 8192-frame ring in equal packets.
@(test)
performance_bench :: proc(t: ^testing.T) {
	when !#config(SIG_PERFORMANCE_BENCH, false) {return}
	p := new(m.Page)
	defer free(p)
	for &v in p.samples {v = {0.125, -0.5}}
	p.write = m.CAPACITY
	port := m.Port {
		current = p,
	}
	out: [1024][2]f32
	fmt.printfln("page %d bytes", size_of(m.Page))
	tr := new(m.Transcript)
	defer free(tr)
	fmt.printfln(
		"transcript %d bytes, note %d bytes",
		size_of(m.Transcript),
		size_of(m.Played_Note),
	)
	events: [m.MAX_NOTES]m.Note
	for i in 0 ..< len(events) / 2 {
		events[2 * i] = {0, 60, 90, i, 0}
		events[2 * i + 1] = {0, 60, 0, i, 0}
	}
	// Mirror the producer's writes on a held key and an event storm.
	for count in ([2]int{0, len(events)}) {
		keys: m.Played_Keys
		times: [257]f64
		for &ns in times {
			context.allocator, context.temp_allocator =
				mem.panic_allocator(), mem.panic_allocator()
			start := time.tick_now()
			for i in 0 ..< m.CAPACITY / m.BLOCK {
				m.publish_played(p, &keys, u32(i * m.BLOCK), events[:count])
			}
			ns = f64(time.tick_since(start)) / (m.CAPACITY / m.BLOCK)
		}
		slice.sort(times[:])
		fmt.printfln("publish %d events median %.1f ns p95 %.1f ns", count, times[128], times[244])
	}
	for mode in ([?]string{"off", "held", "dense"}) {
		keys: m.Played_Keys
		for block in 0 ..< m.CAPACITY / m.BLOCK {
			notes: []m.Note
			if mode == "dense" {
				notes = events[:]
			} else if block == 0 {
				notes = events[:1]
			} else if block == 48 {
				notes = events[1:2]
			}
			m.publish_played(p, &keys, u32(block * m.BLOCK), notes)
		}
		tap := tr if mode != "off" else nil
		for n in ([?]int{128, 1024}) {
			times: [257]f64
			for &ns in times {
				p.read = 0
				tr^ = {}
				{
					context.allocator, context.temp_allocator =
						mem.panic_allocator(), mem.panic_allocator()
					start := time.tick_now()
					for _ in 0 ..< m.CAPACITY / n {m.mix(&port, out[:n], 0.5, nil, tap)}
					ns = f64(time.tick_since(start)) / f64(m.CAPACITY / n)
				}
				if !testing.expect(t, p.read == p.write && p.underruns == 0) {return}
				if tap != nil {
					m.finish_performance(tap, 0, m.CAPACITY)
					take, why := m.performance(tap)
					count := m.CAPACITY / m.BLOCK * (m.MAX_NOTES / 2) if mode == "dense" else 1
					if !testing.expect(t, why == "" && len(take.notes) == count) {return}
				}
			}
			slice.sort(times[:])
			fmt.printfln(
				"%s %d frames median %.1f ns p95 %.1f ns",
				mode,
				n,
				times[128],
				times[244],
			)
		}
	}
	testing.expect(t, out[0].x > 0 && out[0].y < 0)
}
