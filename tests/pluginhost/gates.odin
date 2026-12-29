package fixture_entry

// Keep every offline note ID distinct. Updating a gate must not rescan
// the entire score. A wider accumulator keeps MIDI-level sums exact.
Gates :: struct {
	levels: [32768]f32,
	sum:    f64,
}

set_gate :: proc "contextless" (g: ^Gates, id: int, level: f32) {
	g.sum += f64(level) - f64(g.levels[id])
	g.levels[id] = level
}
