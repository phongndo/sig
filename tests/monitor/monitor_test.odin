package test_monitor

import m "../../src/monitor"
import "core:testing"

@(test)
attachment :: proc(t: ^testing.T) {
	parent, ok := m.create(128, 120000, {{id = 2, value = 0.375}})
	testing.expect(t, ok)
	if !ok {return}
	defer m.close(&parent)
	child, attached := m.attach(m.name(&parent))
	testing.expect(t, attached)
	if !attached {return}
	defer m.close(&child)
	m.unlink(&parent)
	testing.expect(t, child.page.initial_count == 1 && child.page.initial[0].value == 0.375)
	testing.expect(t, m.send_control(parent.page, {1, 0.5}))
	testing.expect(t, m.send_control(parent.page, {1, 0.75}))
	values: [m.MAX_CHANGES]m.Control
	testing.expect(t, m.drain_controls(child.page, &values) == 1 && values[0].value == 0.75)
	testing.expect(t, m.drain_controls(child.page, &values) == 0)
	for bad in ([]string{"", "../file", "sig-p-00000000000000000000000z"}) {
		_, valid := m.attach(bad)
		testing.expect(t, !valid)
	}
}
