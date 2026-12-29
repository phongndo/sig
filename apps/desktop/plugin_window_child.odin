package main

import "../../src/pluginwindow"

// Only the private, pre-startup child entry point may import this bridge.
plugin_window_child :: proc(args: []string) -> int {
	return pluginwindow.run(args)
}
