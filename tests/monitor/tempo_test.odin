package test_monitor

import m "../../src/monitor"
import "core:testing"

@(test)
tempo_startup :: proc(t: ^testing.T) {
	points: [m.MAX_TEMPOS + 1][2]u32
	for &p, i in points {p = {u32(i + 1), u32(120000 + i)}}
	_, too_many := m.create(128, 120000, nil, tempos = points[:])
	testing.expect(t, !too_many)
	_, mixed := m.create(128, 120000, nil, audition = true, tempos = points[:1])
	testing.expect(t, !mixed)
	meters := make([][2]u32, m.MAX_METERS + 1)
	defer delete(meters)
	for &pair, i in meters {pair = {u32(3 * i + 1), u32(i % 16 + 1) << 16 | 8}}
	_, excess := m.create(128, 120000, nil, meters = meters)
	testing.expect(t, !excess)
	_, audition := m.create(128, 120000, nil, audition = true, meters = meters[:1])
	testing.expect(t, !audition)
	parent, ok := m.create(
		128,
		120000,
		nil,
		tempos = points[:m.MAX_TEMPOS],
		meters = meters[:m.MAX_METERS],
	)
	if !testing.expect(t, ok) {return}
	defer m.close(&parent)
	p := parent.page
	for n in ([2]int{-1, m.MAX_TEMPOS + 1}) {
		p.tempo_count = n
		bad, accepted := m.attach(m.name(&parent))
		if accepted {m.close(&bad)}
		testing.expect(t, !accepted)
	}
	p.tempo_count = m.MAX_TEMPOS
	for n in ([2]int{-1, m.MAX_METERS + 1}) {
		p.meter_count = n
		bad, accepted := m.attach(m.name(&parent))
		if accepted {m.close(&bad)}
		testing.expect(t, !accepted)
	}
	p.meter_count = m.MAX_METERS
	p.audition = true
	wrong, mixed_mode := m.attach(m.name(&parent), audition = true)
	if mixed_mode {m.close(&wrong)}
	testing.expect(t, !mixed_mode)
	p.audition = false
	child, accepted := m.attach(m.name(&parent))
	if !testing.expect(t, accepted) {return}
	defer m.close(&child)
	testing.expect_value(t, child.page.tempo_count, m.MAX_TEMPOS)
	for pair, i in child.page.tempos {if !testing.expect_value(t, pair, points[i]) {return}}
	testing.expect_value(t, child.page.meter_count, m.MAX_METERS)
	for pair, i in child.page.meters {if !testing.expect_value(t, pair, meters[i]) {return}}
	testing.expect(t, p.write == 0 && p.read == 0 && p.phase == .Opening)
}
