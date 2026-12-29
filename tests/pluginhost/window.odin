package fixture_entry

import "base:runtime"
import "core:os"
import "core:time"

// Synthetic failure points. Entered only by the explicit window tests.
window_save :: proc "contextless" (seed: f64) {
	if seed == 0.1875 {
		context = runtime.default_context()
		time.sleep(5 * time.Second)
	}
}

window_close :: proc "contextless" (seed: f64) {
	if seed == 0.4375 {
		context = runtime.default_context()
		// The staged bytes exist. A bad teardown must still veto adoption.
		os.exit(23)
	}
}

window_value :: proc "contextless" (seed: f64, soft: bool) -> f64 {
	if soft && seed == 0.625 {return 0.875}
	if seed == 0.75 && !soft {return 0.625}
	return 0.3125
}
